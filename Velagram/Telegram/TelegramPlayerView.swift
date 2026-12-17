import SwiftUI
import os
import AVKit
import MediaPlayer
import MediaAccessibility
import VLCKit
import GoogleCastDynamic
import UniformTypeIdentifiers

struct PlayerTrackChoice: Identifiable, Equatable {
    let id: String
    let name: String
    let selected: Bool
}

/// A new presentation replaces any previous Telegram playback, even if an
/// interrupted SwiftUI dismissal failed to deliver the old view's cleanup.
@MainActor private enum TelegramPlaybackOwnership {
    private static weak var active: TelegramPlayerSession?
    static func claim(_ session: TelegramPlayerSession) {
        guard active !== session else { return }
        let previous = active
        active = session
        previous?.stop()
    }
    static func release(_ session: TelegramPlayerSession) {
        if active === session { active = nil }
    }
}

@MainActor @Observable final class TelegramPlayerSession {
    enum Lifecycle: String { case idle, preparing, playing, paused, buffering, seeking, stopping, stopped, failed }
    private(set) var lifecycle: Lifecycle = .idle
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var retirementTask: Task<Void, Never>?
    @ObservationIgnored private var speedMeter = PlaybackSpeedMeter()
    @ObservationIgnored private var vlcWasPlaying = false
    @ObservationIgnored private var engineBuffering = false
    @ObservationIgnored private var lastCheckpoint: TimeInterval = 0
    @ObservationIgnored private var savedCompletion = false
    @ObservationIgnored private var speedMismatchWindows = 0
    @ObservationIgnored private var reportedRateLimitations: Set<Float> = []
    @ObservationIgnored private var wasExternalPlaybackActive = false
    @ObservationIgnored private var lastSourceHistoryID: String?
    private(set) var effectiveRate: Double?
    var requestedRate: Float { temporaryRate ? 2 : rate }
    var engineAcknowledgedRate: Float { useNative ? nativePlayer.rate : appliedRate }
    let engine = PlayerEngineAdapter()
    var player: VLCMediaPlayer {
        get { engine.player }
        set { engine.player = newValue }
    }
    var nativePlayer: AVPlayer { engine.nativePlayer }
    @ObservationIgnored private var presentationTask: Task<Void, Never>?
    @ObservationIgnored private var retainedNativeControls: TelegramPlaybackController?
    private(set) var nativePiPInProgress = false
    func nativeControls() -> TelegramPlaybackController {
        if let retainedNativeControls { return retainedNativeControls }
        let controls = TelegramPlaybackController()
        controls.session = self; controls.delegate = controls
        controls.player = nativePlayer
        controls.speeds = [Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2].map { AVPlaybackSpeed(rate: $0, localizedName: String(format: "%.2g×", $0)) }
        controls.showsPlaybackControls = true
        controls.allowsPictureInPicturePlayback = true
        controls.canStartPictureInPictureAutomaticallyFromInline = true
        controls.updatesNowPlayingInfoCenter = false
        controls.entersFullScreenWhenPlaybackBegins = false
        controls.exitsFullScreenWhenPlaybackEnds = false
        retainedNativeControls = controls
        synchronizeNativePlaybackSpeed()
        return controls
    }
    func beginPresentation(environment: AppEnvironment? = nil) {
        guard presentationTask == nil else { return }
        presentationTask = Task { [weak self] in await self?.start(environment: environment) }
    }
    func presentationDisappeared() {
        guard !nativePiPInProgress, UIApplication.shared.applicationState == .active else { return }
        stop()
    }
    func nativePiPChanged(_ inProgress: Bool) {
        guard !stopped else { nativePiPInProgress = false; return }
        nativePiPInProgress = inProgress
        releaseTemporarySpeed()
        applyNativePlaybackRate()
    }
    private func synchronizeNativePlaybackSpeed() {
        if abs(nativePlayer.defaultRate - requestedRate) > 0.001 { nativePlayer.defaultRate = requestedRate }
        guard !nativePiPInProgress, let controls = retainedNativeControls,
              controls.selectedSpeed?.rate != requestedRate,
              let speed = controls.speeds.first(where: { abs($0.rate - requestedRate) < 0.001 }) else { return }
        controls.selectSpeed(speed)
    }
    private func applyNativePlaybackRate() {
        synchronizeNativePlaybackSpeed()
        guard nativePlayer.timeControlStatus != .paused else { return }
        if nativePlayer.isExternalPlaybackActive {
            // Reissue the playback command to the AirPlay transport, including
            // when it is waiting for data. Updating AVKit's menu alone is not
            // sufficient after a route or item replacement.
            nativePlayer.playImmediately(atRate: requestedRate)
        } else if abs(nativePlayer.rate - requestedRate) > 0.001 {
            nativePlayer.rate = requestedRate
        }
    }
    @ObservationIgnored private var audioOwner: UUID?
    var canPictureInPicture: Bool { pipController != nil }
    func startPictureInPicture() { if !stopped { pipController?.startPictureInPicture() } }
    let store: TelegramStore
    let catalogRequest: PlaybackRequest?
    let library: LibraryStore?
    var nextCatalogRequest: PlaybackRequest? {
        didSet {
            if catalogCompleted, let catalogRequest, let nextCatalogRequest {
                library?.markFinished(request: catalogRequest, nextRequest: nextCatalogRequest)
            }
        }
    }
    var skipSegments: [PlaybackSkipSegment] = []
    private var catalogCompleted = false
    var playbackEnded: Bool { ended }
    var catchup: LiveChannel?
    var resumePlayback = true
    private let rememberPlayback: Bool
    var current: TelegramMedia
    var queue: [TelegramMedia]
    var failure: String?
    var notice: String?
    private let ui = PlayerUIState()
    var opening: Bool {
        get { ui.opening }
        set { if ui.opening != newValue { ui.opening = newValue } }
    }
    var playing: Bool {
        get { ui.playing }
        set { if ui.playing != newValue { ui.playing = newValue } }
    }
    var buffering: Bool {
        get { ui.buffering }
        set { if ui.buffering != newValue { ui.buffering = newValue } }
    }
    var videoDimensions: CGSize = .zero
    private var lastDetailsRefresh: TimeInterval = 0
    var transfer = PlaybackTransferSnapshot()
    var diagnostics: PlaybackDiagnostics?
    var diagnosticsURL: URL? { diagnostics?.recordingEnabled == true ? diagnostics?.url : nil }
    private var metricsTask: Task<Void, Never>?
    private var nowPlayingArtworkTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var nowPlayingArtworkGeneration = UUID()
    private var subtitleDiscoveryTask: Task<Void, Never>?
    private var nativeSubtitleTask: Task<Void, Never>?
    private var nativeSubtitleTimingTask: Task<Void, Never>?
    private var nativeSubtitleServer: HLSSubtitleLoopbackServer?
    private var nativeSubtitleVideoServer: TelegramStreamServer?
    private var nativeSubtitleVideoHost: String?

    private var supportsNativeSubtitleInjection: Bool {
        guard let originalURL else { return false }
        let ext = originalURL.pathExtension.lowercased()
        if ext == "m3u8" { return true }
        return ["mp4", "m4v", "mov"].contains(ext) && (server != nil || originalURL.isFileURL)
    }

    private func nativeSubtitleSource(_ url: URL, networkHost: String?) async throws -> (URL, TelegramStreamServer?) {
        if url.pathExtension.lowercased() == "m3u8" { return (url, nil) }
        if networkHost == nil, let server { return (try await server.publishFragmentedMP4(), nil) }
        if let nativeSubtitleVideoServer, nativeSubtitleVideoHost == networkHost {
            return (try await nativeSubtitleVideoServer.publishFragmentedMP4(), nativeSubtitleVideoServer)
        }
        let local = url.isFileURL ? url : TelegramDownloads.shared.local(current)
        let source = try TelegramStreamServer(transport: store.transport, media: current,
                                              networkSharing: networkHost != nil, localFile: local)
        _ = try await source.start(filename: current.name)
        let playlist = try await source.publishFragmentedMP4()
        try Task.checkCancellation()
        return (playlist, source)
    }
    var nativeSubtitleError: String?
    private var nativeSubtitleSelection: HLSSubtitleRendition?
    private var nativeSubtitleOption: AVMediaSelectionOption?
    var isPreparingNativeSubtitle: Bool { nativeSubtitleTask != nil }

    private var subtitleFileKey: String {
        if let unique = current.remoteUniqueID, !unique.isEmpty { return "telegram-file:" + unique }
        if current.chatID != 0 || current.messageID != 0 {
            return "telegram-message:\(current.chatID):\(current.messageID)"
        }
        return "telegram-url:" + (originalURL?.absoluteString ?? current.name)
    }

    private var subtitlePreferenceKey: String { "velagram.subtitle.selection." + subtitleFileKey }

    private func installNativeSubtitle(_ rendition: HLSSubtitleRendition, select: Bool = true, networkHost: String? = nil) {
        nativeSubtitleTimingTask?.cancel(); nativeSubtitleTimingTask = nil
        guard let originalURL else { return }
        nativeSubtitleTask?.cancel()
        nativeSubtitleError = nil
        let token = generation
        let fileKey = subtitleFileKey
        let offset = subtitleDelay
        nativeSubtitleTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled, generation == token { nativeSubtitleTask = nil } }
            do {
                let (streamURL, videoServer) = try await nativeSubtitleSource(originalURL, networkHost: networkHost)
                let source = PlaybackSource(url: streamURL, headers: sourceHeaders, subtitles: [],
                                            preferredPeakBitRate: nil)
                let asset = try await HLSSubtitleInjector.prepare(
                    source: source, renditions: [rendition], timingOffset: offset, client: HTTPClient()
                )
                defer { try? FileManager.default.removeItem(at: asset.workingDirectory) }
                try Task.checkCancellation()
                let server = HLSSubtitleLoopbackServer(host: networkHost ?? "127.0.0.1")
                let url = try await server.publish(asset)
                let playbackAsset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": sourceHeaders])
                let stagedItem = AVPlayerItem(asset: playbackAsset)
                stagedItem.preferredForwardBufferDuration = 5
                let stagingPlayer = AVPlayer(playerItem: stagedItem)
                stagingPlayer.allowsExternalPlayback = false
                defer { stagingPlayer.replaceCurrentItem(with: nil) }
                guard let group = try await playbackAsset.loadMediaSelectionGroup(for: .legible),
                      let option = group.options.first(where: { asset.displayNames.contains($0.displayName) }) else {
                    throw AppError.decoding("Native subtitle track")
                }
                let audio = try await playbackAsset.loadMediaSelectionGroup(for: .audible)
                let deadline = ContinuousClock.now + .seconds(15)
                while stagedItem.status == .unknown, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard stagedItem.status == .readyToPlay else { throw stagedItem.error ?? URLError(.timedOut) }
                try Task.checkCancellation()
                guard !stopped, generation == token, !casting else { return }
                // AVFoundation can retain the staged item's association with
                // its first player even after that player detaches it.
                let candidate = AVPlayerItem(asset: playbackAsset)
                candidate.preferredForwardBufferDuration = 5
                let oldItem = nativePlayer.currentItem
                let audioName = nativeAudioGroup.flatMap { oldItem?.currentMediaSelection.selectedMediaOption(in: $0)?.displayName }
                let position = nativePlayer.currentTime()
                let shouldPlay = nativePlayer.timeControlStatus != .paused
                nativePlayer.replaceCurrentItem(with: candidate)
                nativeSubtitleServer = server
                nativeSubtitleVideoServer = videoServer
                nativeSubtitleVideoHost = networkHost
                nativeSubtitleSelection = rendition
                nativeSubtitleOption = option
                nativeAudioGroup = audio
                nativeTextGroup = group
                nativeTracksLoaded = true
                nativePlayer.appliesMediaSelectionCriteriaAutomatically = false
                candidate.select(select ? option : nil, in: group)
                if let audio, let match = audio.options.first(where: { $0.displayName == audioName }) {
                    candidate.select(match, in: audio)
                }
                if position.isNumeric {
                    candidate.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
                }
                if shouldPlay { nativePlayer.playImmediately(atRate: requestedRate) }
                externalCues = []
                subtitleText = ""
                externalSubtitleSource = rendition.subtitle
                subtitleName = select ? option.displayName : "Off"
                playbackURL = url
                refreshNativeTracks()
                if rememberPlayback { await SubtitleRenditionCache.shared.store(rendition: rendition, contentID: fileKey) }
                guard !Task.isCancelled, !stopped, generation == token, nativePlayer.currentItem === candidate else { return }
                recordNativeSubtitleSelection()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, !stopped, generation == token else { return }
                if originalURL.pathExtension.lowercased() != "m3u8", nativeSubtitleSelection == nil,
                   (error as? URLError)?.code == .cannotDecodeContentData {
                    showSubtitleOverlay(rendition.cues, name: rendition.subtitle.label, source: rendition.subtitle)
                    nativeSubtitleError = "Native subtitles are unavailable for this file. Subtitles are displayed on this device."
                    return
                }
                nativeSubtitleError = "Could not add the native subtitle track."
                notice = nativeSubtitleError
            }
        }
    }

    private func recordNativeSubtitleSelection() {
        guard let rendition = nativeSubtitleSelection, let group = nativeTextGroup,
              let item = nativePlayer.currentItem else { return }
        let selected = item.currentMediaSelection.selectedMediaOption(in: group)
        subtitleName = selected?.displayName ?? "Off"
        let value = selected == nil ? "off" : (selected == nativeSubtitleOption ? rendition.subtitle.syncKey : nil)
        if rememberPlayback, let value, UserDefaults.standard.string(forKey: subtitlePreferenceKey) != value {
            UserDefaults.standard.set(value, forKey: subtitlePreferenceKey)
        }
    }
    private var cacheLease: CacheUsage.Lease?
    private var lastAdvance = ProcessInfo.processInfo.systemUptime
    private(set) var userPaused = false
    var useNative = false
    var casting = false
    var pipController: (any VLCPictureInPictureWindowControlling)?
    weak var pipAdapter: VLCPiPMediaController?
    var hasExternalSubtitles: Bool { !externalCues.isEmpty || nativeSubtitleSelection != nil }
    private var externalRenderedByVLC = false
    var clock: PlayerPlaybackClock { engine.clock }
    var position: Double {
        get { clock.position }
        set { if clock.position != newValue { clock.position = newValue } }
    }
    var duration: Double {
        get { ui.duration }
        set { if ui.duration != newValue { ui.duration = newValue } }
    }
    var rate: Float = 1
    private(set) var speedLocked = false
    var temporaryRate = false
    private(set) var appliedRate: Float = 1
    private var pendingRateChange: (rate: Float, time: TimeInterval)?
    var audioDelay: Double = 0
    var subtitleDelay: Double = 0
    var subtitleText = ""
    var subtitleName = "Automatic"
    var audioTracks: [PlayerTrackChoice] = []
    var textTracks: [PlayerTrackChoice] = []
    var sleepDeadline: Date?
    var fitToFill = false {
        didSet { if rememberPlayback, let catalogRequest { library?.updatePlayerZoomedToFill(fitToFill, for: catalogRequest) } }
    }
    private var nativeAudioGroup: AVMediaSelectionGroup?
    private var nativeTextGroup: AVMediaSelectionGroup?
    private var nativeTracksLoaded = false
    @ObservationIgnored private var embeddedCaptions = MatroskaCaptionCache()
    private var embeddedTextID: String?
    private var embeddedTrackIndex: Int?
    @ObservationIgnored private var captionIndex = PlaybackCaptionIndex(cues: [])
    private(set) var externalCues: [SubtitleCue] = [] {
        didSet {
            captionIndex = PlaybackCaptionIndex(cues: externalCues)
            let text = useNative || !externalRenderedByVLC ? captionIndex.text(at: position - subtitleDelay) : ""
            if subtitleText != text { subtitleText = text }
        }
    }
    private(set) var externalSubtitleSource: SubtitleSource?
    private var selectedSubtitleID = "auto"
    private var playbackURL: URL?
    private var originalURL: URL?
    private var airPlayAttempted = false
    private var server: TelegramStreamServer?
    private var networkServer: TelegramStreamServer?
    private var networkURL: URL?
    private var resumed = false
    private var ended: Bool {
        get { ui.ended }
        set { if ui.ended != newValue { ui.ended = newValue } }
    }
    private var stopped = false
    var isClosed: Bool { stopped }
    private var nativeFallbackAttempted = false
    private var vlcEvents: VLCPlaybackEvents?
    private var pendingResume: Double?
    private(set) var catchupOffset: Double = 0
    private var openingCatchupSeek = false
    private var catchupClock: CatchupPlaybackClock?
    private var catchupSwitchTask: Task<Void, Never>?
    private var lastPersistedSecond = -1
    private var interruptionWasPlaying = false
    private var notificationTokens: [NSObjectProtocol] = []
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var previousIdleDisabled = false
    var progressID: String { catchup.map { "iptv:" + $0.id } ?? current.remoteURL.map { "remote:" + LiveChannel.identity($0.absoluteString) } ?? "telegram:\(current.id)" }
    private var rateKey: String { current.episode == nil ? progressID : "series:\(current.seriesKey)" }
    var next: TelegramMedia? {
        guard let index = queue.firstIndex(where: { $0.id == current.id }), index + 1 < queue.count else { return nil }
        return queue[index + 1]
    }
    init(media: TelegramMedia, store: TelegramStore, queue: [TelegramMedia], catalogRequest: PlaybackRequest? = nil, library: LibraryStore? = nil, rememberPlayback: Bool = true) {
        self.rememberPlayback = rememberPlayback
        current = media; self.store = store; self.queue = queue; self.catalogRequest = catalogRequest; self.library = library
        useNative = Self.prefersNative(media)
    }
    var sourceHistoryID: String?
    var sourceHeaders: [String: String] = [:]
    private var captionAppearance = SystemCaptionStyle.current()
    func refreshCaptionAppearance() {
        let style = SystemCaptionStyle.current()
        guard style != captionAppearance else { return }
        captionAppearance = style
        // Caption appearance changes do not restart or reconfigure the decoder.
        // Parsed captions read the device style directly in the overlay.
    }
    nonisolated static func prefersNative(_ media: TelegramMedia) -> Bool {
        let supported = ["mp4", "m4v", "mov", "movpkg", "m3u8", "mp3", "m4a", "aac"]
        let extensions = [(media.name as NSString).pathExtension.lowercased(), media.remoteURL?.pathExtension.lowercased() ?? ""]
        if extensions.contains(where: supported.contains) { return true }
        if extensions.contains(where: { ["mkv", "webm", "avi", "ts"].contains($0) }) { return false }
        let mime = media.mimeType.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return ["video/mp4", "video/x-m4v", "video/quicktime", "audio/mp4", "audio/mpeg", "audio/aac", "application/vnd.apple.mpegurl", "application/x-mpegurl"].contains(mime)
    }
    func start(environment: AppEnvironment? = nil) async {
        guard !Task.isCancelled, stopped || lifecycle == .idle || lifecycle == .failed else { return }
        let token = UUID(); generation = token
        TelegramPlaybackOwnership.claim(self)
        lifecycle = .preparing
        await VLCSessionLifetime.waitUntilRetired()
        guard !Task.isCancelled, generation == token else {
            if stopped, lifecycle == .stopping { lifecycle = .stopped }
            return
        }
        lifecycle = .preparing
        if retirementTask != nil { player = VLCMediaPlayer(); retirementTask = nil }
        subtitleDiscoveryTask?.cancel()
        nativeSubtitleTimingTask?.cancel(); nativeSubtitleTimingTask = nil
        nativeSubtitleTask?.cancel(); nativeSubtitleTask = nil; nativeSubtitleServer = nil; nativeSubtitleSelection = nil; nativeSubtitleOption = nil; nativeSubtitleVideoServer = nil; nativeSubtitleVideoHost = nil
        metricsTask?.cancel()
        embeddedTextID = nil; embeddedTrackIndex = nil; embeddedCaptions = MatroskaCaptionCache()
        diagnostics = PlaybackDiagnostics(total: current.size, recordingEnabled: UserDefaults.standard.bool(forKey: "player.diagnosticsEnabled"))
        diagnostics?.event("start", ["native_preferred": Self.prefersNative(current) ? 1 : 0, "total": Double(current.size)])
        transfer = .init(); lastAdvance = ProcessInfo.processInfo.systemUptime; userPaused = false
        stopped = false; failure = nil; opening = true; resumed = false; ended = false; position = 0; appliedRate = 1; pendingRateChange = nil
        speedMeter.reset(); effectiveRate = nil; speedMismatchWindows = 0; reportedRateLimitations = []; lastCheckpoint = ProcessInfo.processInfo.systemUptime
        catchupOffset = 0; openingCatchupSeek = false
        catchupClock = nil
        externalCues = []; externalSubtitleSource = nil; externalRenderedByVLC = false; selectedSubtitleID = "auto"; subtitleName = "Automatic"
        textTracks = []; audioTracks = []; nativeFallbackAttempted = false
        let timing = UserDefaults.standard.dictionary(forKey: "velagram.telegram.timing.\(progressID)") as? [String: Double] ?? [:]
        audioDelay = timing["audio"] ?? 0; subtitleDelay = timing["subtitle"] ?? 0
        if let catalogRequest { fitToFill = library?.isPlayerZoomedToFill(for: catalogRequest) ?? false }
        duration = catchup?.catchupContext?.duration ?? max(Double(current.duration), VelagramStore.shared.progress[progressID]?.duration ?? 0)
        do {
            if cacheLease == nil {
                let acquired = try await CacheUsage.shared.waitForReader(resources: CacheUsage.resources(fileID: current.fileID, chatID: current.chatID, url: TelegramDownloads.shared.local(current) ?? current.remoteURL))
                guard !Task.isCancelled, !stopped, generation == token else { acquired.release(); return }
                cacheLease = acquired
            }
            try Task.checkCancellation(); guard !stopped, generation == token else { return }
            audioOwner = token
            try await PlaybackAudioSession.shared.activate(owner: token)
            guard !Task.isCancelled, !stopped, generation == token else {
                await PlaybackAudioSession.shared.deactivate(owner: token)
                return
            }
            let orientation = PlayerOrientationPreference(rawValue: UserDefaults.standard.string(forKey: "player.orientation") ?? "") ?? .autoRotate
            AppOrientationController.shared.beginPlayback(using: orientation)
            if notificationTokens.isEmpty { previousIdleDisabled = UIApplication.shared.isIdleTimerDisabled; installSystemControls() }
            UIApplication.shared.isIdleTimerDisabled = true
            if let catalogRequest { TelegramDownloads.shared.track(current, request: catalogRequest, store: store) }
            else { TelegramDownloads.shared.trackRaw(current, store: store) }
            configureNowPlayingArtwork(environment: environment)
            let url: URL
            if let local = TelegramDownloads.shared.local(current) { url = local }
            else if let remote = current.remoteURL { url = remote }
            else {
                let message = try await store.transport.call("getMessage", ["chat_id": .integer(current.chatID), "message_id": .integer(current.messageID)])
                try Task.checkCancellation(); guard !stopped, generation == token else { return }
                if let fresh = TelegramMedia.parse(message) { current = fresh }
                let stream = try TelegramStreamServer(transport: store.transport, media: current, diagnostics: diagnostics) { [weak self] message in
                    Task { @MainActor [weak self] in guard let self, !self.stopped, self.generation == token else { return }; self.failure = message; self.opening = false }
                }
                server = stream; url = try await stream.start(filename: current.name)
            }
            try Task.checkCancellation(); guard !stopped, generation == token else { return }
            playbackURL = url; originalURL = url
            let remembered = UserDefaults.standard.dictionary(forKey: "velagram.telegram.playbackRates") as? [String: Double] ?? [:]
            let defaultRate = UserDefaults.standard.object(forKey: "player.defaultPlaybackRate") as? Double ?? 1
            rate = Float(catalogRequest.flatMap { library?.playbackRate(for: $0, defaultRate: defaultRate) } ?? remembered[rateKey] ?? defaultRate)
            if rememberPlayback, current.chatID != 0 { store.remember(current) }
            useNative = Self.prefersNative(current)
            let savedNativeSubtitle = useNative && supportsNativeSubtitleInjection
                ? UserDefaults.standard.string(forKey: subtitlePreferenceKey) : nil
            if let environment, catalogRequest != nil, subtitlesEnabled, savedNativeSubtitle == nil, !OfflineConnectivity.shared.isOffline {
                if UserDefaults.standard.string(forKey: "player.subtitleLoadingMode") == SubtitleLoadingMode.completeBeforePlayback.rawValue {
                    await loadPreferredSubtitles(environment: environment)
                    try Task.checkCancellation(); guard !stopped, generation == token else { return }
                } else {
                    subtitleDiscoveryTask = Task { [weak self] in guard let self else { return }; await self.loadPreferredSubtitles(environment: environment) }
                }
            }
            if useNative { openNative(url) } else { try await openVLC(url) }
            if let savedNativeSubtitle, savedNativeSubtitle != "off" {
                let key = subtitleFileKey
                subtitleDiscoveryTask = Task { [weak self] in
                    let cached = await SubtitleRenditionCache.shared.cachedRenditions(for: key)
                    guard let self, !Task.isCancelled, !stopped, generation == token,
                          nativeSubtitleTask == nil, let entry = cached.first(where: {
                              $0.rendition.subtitle.syncKey == savedNativeSubtitle
                          }) else { return }
                    installNativeSubtitle(entry.rendition)
                }
            }
            startMetrics()
            configureCasting()
            while !Task.isCancelled && !stopped && generation == token {
                await update()
                if let deadline = sleepDeadline, Date() >= deadline { pause(); sleepDeadline = nil; notice = "Sleep timer finished" }
                if failure != nil { pause(); stop(); lifecycle = .failed; return }
                if ended, catalogRequest == nil, next != nil, UserDefaults.standard.object(forKey: "player.autoNext") as? Bool ?? true {
                    await playQueueNext(); return
                }
                try await Task.sleep(for: .milliseconds(externalCues.isEmpty ? 500 : 100))
            }
            if generation == token, !stopped { stop() }
        } catch {
            guard generation == token else { return }
            if !Task.isCancelled && !stopped {
                diagnostics?.event("start_error", ["code": Double((error as NSError).code)])
                opening = false; failure = error.localizedDescription
                stop(); lifecycle = .failed
            } else if !stopped { stop() }
        }
    }
    private func startMetrics() {
        let token = generation
        metricsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.stopped, self.generation == token else { return }
                if self.current.remoteURL == nil, let id = self.current.fileID {
                    if let json = try? await self.store.transport.call("getFile", ["file_id": .integer(Int64(id))], timeout: 3), let file = TelegramFile(json) {
                        guard !Task.isCancelled, !self.stopped, self.generation == token else { return }
                        self.diagnostics?.sample(file)
                        await self.refreshEmbeddedCaptions(file: file)
                    }
                }
                self.transfer = self.diagnostics?.snapshot() ?? .init()
                if self.diagnostics?.recordingEnabled == true {
                var values: [String: Double] = ["position": self.position, "duration": self.duration, "opening": self.opening ? 1 : 0, "buffering": self.buffering ? 1 : 0, "playing": self.playing ? 1 : 0, "native": self.useNative ? 1 : 0, "system_volume": Double(AVAudioSession.sharedInstance().outputVolume), "audio_delay_seconds": self.audioDelay, "requested_rate": Double(self.requestedRate), "applied_rate": Double(self.engineAcknowledgedRate), "temporary_rate": self.temporaryRate ? 1 : 0, "application_state": Double(UIApplication.shared.applicationState.rawValue), "subtitle_delay_seconds": self.subtitleDelay,
                    "downloaded": Double(self.transfer.downloaded), "total": Double(self.transfer.total), "bytes_per_second": self.transfer.bytesPerSecond, "served_bytes": Double(self.transfer.delivered), "waiting_reads": Double(self.transfer.waitingReads), "download_active": self.transfer.downloading ? 1 : 0, "prefix_offset": Double(self.transfer.prefixOffset), "prefix_bytes": Double(self.transfer.prefixBytes)]
                if !self.useNative, let media = self.player.media {
                    let stats = media.statistics
                    values["vlc_state"] = Double(self.player.state.rawValue)
                    values["input_bytes"] = Double(stats.readBytes); values["demux_bytes"] = Double(stats.demuxReadBytes)
                    values["decoded_video"] = Double(stats.decodedVideo); values["decoded_audio"] = Double(stats.decodedAudio)
                    values["displayed_frames"] = Double(stats.displayedPictures); values["lost_frames"] = Double(stats.lostPictures)
                    values["played_audio"] = Double(stats.playedAudioBuffers); values["lost_audio"] = Double(stats.lostAudioBuffers)
                }
                values["effective_rate"] = self.effectiveRate
                self.diagnostics?.event("sample", values)
                }
                try? await Task.sleep(for: .seconds(self.embeddedTrackIndex != nil ? 1 : 3))
            }
        }
    }
    private func refreshEmbeddedCaptions(file: TelegramFile) async {
        let token = generation
        guard !useNative, (current.name as NSString).pathExtension.lowercased() == "mkv",
              selectedSubtitleID != "off", selectedSubtitleID != "external",
              let path = TelegramFileReader.readablePath(file.localPath) else { return }
        if externalCues.isEmpty, let index = player.textTracks.firstIndex(where: { $0.isSelected }) {
            embeddedTrackIndex = index; embeddedTextID = player.textTracks[index].trackId
        }
        guard let index = embeddedTrackIndex, let id = embeddedTextID else { return }
        let position = self.position
        if let cues = try? await embeddedCaptions.captions(path: path, offset: file.completed ? 0 : file.downloadOffset,
            prefix: file.completed ? file.size : file.downloadedPrefixSize, position: position, trackIndex: index),
           !stopped, generation == token, !Task.isCancelled, embeddedTextID == id, !cues.isEmpty,
           !externalCues.isEmpty || cues.contains(where: { $0.endTime >= position && $0.startTime <= position + 3 }) {
            if externalCues != cues { externalCues = cues }
            if player.textTracks.contains(where: { $0.isSelected }) {
                subtitleName = player.textTracks.first(where: { $0.trackId == id })?.trackName ?? subtitleName
                player.deselectAllTextTracks()
                diagnostics?.event("embedded_captions_device_styled", ["cues": Double(cues.count)])
            }
        }
    }
    private func openNative(_ url: URL, autoplay: Bool = true) {
        wasExternalPlaybackActive = false
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": sourceHeaders])); item.preferredForwardBufferDuration = 5
        nativePlayer.allowsExternalPlayback = true; nativePlayer.appliesMediaSelectionCriteriaAutomatically = true
        nativePlayer.replaceCurrentItem(with: item); nativeTracksLoaded = false
        synchronizeNativePlaybackSpeed()
        if autoplay { nativePlayer.playImmediately(atRate: requestedRate) } else { nativePlayer.pause() }
    }
    private func openVLC(_ url: URL) async throws {
        let token = generation
        let expected = player
        // A new SwiftUI canvas is attached on the next render transaction after
        // an engine/source replacement. Never start a VLC video output with nil
        // drawable; dismissal cancels this wait without delaying the UI.
        while true {
            try Task.checkCancellation()
            guard !stopped, generation == token, player === expected else { throw CancellationError() }
            if expected.drawable != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        vlcWasPlaying = false
        guard let media = VLCMedia(url: url) else { throw AppError.noStream }
        // VLC's presentation look-ahead also queues audio/video at the old
        // speed. Multi-second caching therefore delays both entering and leaving
        // 2×. TelegramFileReader retains its separate byte prefetch; keep the
        // decoder/clock queue short without changing decoder or A/V sync policy.
        let isMatroska = [current.name, url.lastPathComponent].contains {
            ($0 as NSString).pathExtension.lowercased() == "mkv"
        } || ["video/x-matroska", "video/matroska"].contains(current.mimeType.lowercased().split(separator: ";").first.map(String.init) ?? "")
        if isMatroska {
            media.addOption(url.isFileURL ? ":file-caching=150" : ":network-caching=200")
        }
        if let referer = sourceHeaders["Referer"] { media.addOption(":http-referrer=" + referer) }
        if let agent = sourceHeaders["User-Agent"] { media.addOption(":http-user-agent=" + agent) }
        let events = VLCPlaybackEvents(); events.session = self; vlcEvents = events; player.delegate = events
        player.media = media; player.play()
    }
    private func update() async {
        let token = generation
        let previous = position
        if casting, let client = GoogleCastPlayback.shared.client {
            position = max(0, client.approximateStreamPosition())
            playing = client.mediaStatus?.playerState == .playing
            buffering = client.mediaStatus?.playerState == .buffering
        } else if useNative {
            if nativePlayer.isExternalPlaybackActive, !airPlayAttempted, current.remoteURL == nil || nativeSubtitleSelection != nil { await prepareAirPlay(); return }
            if nativePlayer.currentItem?.status == .failed, nativeSubtitleSelection != nil, let originalURL {
                let shouldPlay = playing || buffering
                nativeSubtitleServer = nil
                nativeSubtitleSelection = nil
                nativeSubtitleOption = nil; nativeSubtitleVideoServer = nil; nativeSubtitleVideoHost = nil
                pendingResume = position
                resumed = false
                playbackURL = originalURL
                openNative(originalURL, autoplay: shouldPlay)
                notice = "The subtitle stream stopped. Restored the original video."
                return
            }
            if nativePlayer.currentItem?.status == .failed, !nativeFallbackAttempted, let url = playbackURL {
                pendingResume = max(position, library.flatMap { library in catalogRequest.map { library.resumePosition(for: $0) } } ?? 0)
                diagnostics?.event("native_failed_fallback")
                notice = "Apple's player could not play this stream. Switched to the compatibility player."
                nativeFallbackAttempted = true; nativePlayer.pause(); useNative = false; resumed = false
                do { try await openVLC(url) }
                catch { if !stopped, generation == token { failure = error.localizedDescription } }
                return
            }
            let value = nativePlayer.currentTime().seconds
            if value.isFinite { position = max(0, value) }
            let length = nativePlayer.currentItem?.duration.seconds ?? 0
            if catchup == nil, length.isFinite { duration = max(duration, length) }
            playing = nativePlayer.rate > 0; buffering = nativePlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
            let externalPlaybackChanged = wasExternalPlaybackActive != nativePlayer.isExternalPlaybackActive
            wasExternalPlaybackActive = nativePlayer.isExternalPlaybackActive
            // Settings/gestures own speed. PiP transport may reassert a system
            // default, but must never overwrite the user's chosen rate.
            if !temporaryRate, !externalPlaybackChanged, !nativePiPInProgress,
               UIApplication.shared.applicationState == .active, abs(nativePlayer.defaultRate - requestedRate) > 0.001 {
                setRate(nativePlayer.defaultRate)
            } else if externalPlaybackChanged || abs(nativePlayer.defaultRate - requestedRate) > 0.001 ||
                (nativePlayer.timeControlStatus == .playing && abs(nativePlayer.rate - requestedRate) > 0.001) {
                applyNativePlaybackRate()
            }
            if nativePlayer.currentItem?.status == .readyToPlay {
                if !nativeTracksLoaded { await loadNativeTracks() } else if ProcessInfo.processInfo.systemUptime - lastDetailsRefresh >= 5 { lastDetailsRefresh = ProcessInfo.processInfo.systemUptime; refreshNativeTracks() }
                guard !stopped, generation == token else { return }
                if !resumed { await restorePosition() }
                guard !stopped, generation == token else { return }
                opening = false
            }
            ended = resumed && duration > 0 && position >= duration - 0.3 && nativePlayer.rate == 0
        } else {
            playing = player.isPlaying
            if !openingCatchupSeek || player.state == .playing || player.state == .paused {
                let time = max(0, Double(player.time.intValue) / 1000)
                if catchupClock != nil { position = catchupClock!.update(time: time, uptime: ProcessInfo.processInfo.systemUptime) }
                else { position = time }
            }
            if openingCatchupSeek, player.state == .playing {
                openingCatchupSeek = false; opening = false
                requestVLCRate(requestedRate); applyTiming()
                if userPaused { player.pause(); playing = false }
                diagnostics?.event("catchup_seek_ready", ["offset_seconds": catchupOffset])
            }
            let now = ProcessInfo.processInfo.systemUptime
            let refreshDetails = now - lastDetailsRefresh >= 5 || (player.isPlaying && audioTracks.isEmpty)
            if refreshDetails {
                lastDetailsRefresh = now
                if catchup == nil { duration = max(duration, Double(player.media?.length.intValue ?? 0) / 1000) }
                let dimensions = player.videoSize
                if dimensions.width > 0, dimensions.height > 0, videoDimensions != dimensions { videoDimensions = dimensions }
                pipController?.invalidatePlaybackState()
            }
            if position > previous + 0.02 { lastAdvance = ProcessInfo.processInfo.systemUptime }
            if player.state == .opening { buffering = true }
            if player.state == .playing {
                let stalled = ProcessInfo.processInfo.systemUptime - lastAdvance >= 1
                buffering = !userPaused && stalled && (engineBuffering || ProcessInfo.processInfo.systemUptime - lastAdvance > 3)
            }
            if player.state == .paused || player.state == .stopped { buffering = false }
            if player.state == .error { opening = false; failure = "This release could not be decoded. Choose another source or download it and retry." }
            if player.state == .playing, !resumed {
                resumed = true; opening = false; requestVLCRate(requestedRate)
                if !externalCues.isEmpty { player.deselectAllTextTracks() }
                if catalogRequest != nil {
                    let language = UserDefaults.standard.string(forKey: "player.audioLanguage") ?? "en"
                    if let index = player.audioTracks.firstIndex(where: { SubtitleLanguage.canonicalCode($0.language) == SubtitleLanguage.canonicalCode(language) }) { player.selectTrack(at: index, type: .audio) }
                }
                let saved = resumePlayback ? (pendingResume ?? catalogRequest.flatMap { library?.resumePosition(for: $0) } ?? VelagramStore.shared.progress[progressID]?.position ?? 0) : 0
                pendingResume = nil
                if saved > 0, saved < duration - 2 { seek(saved) }
                applyTiming()
            }
            if refreshDetails {
                let audio = player.audioTracks.map { PlayerTrackChoice(id: $0.trackId, name: $0.trackName, selected: $0.isSelected) }
                let text = player.textTracks.map { PlayerTrackChoice(id: $0.trackId, name: $0.trackName, selected: $0.trackId == embeddedTextID || ($0.isSelected && externalCues.isEmpty)) }
                if audioTracks != audio { audioTracks = audio }
                if textTracks != text { textTracks = text }
            }
            if selectedSubtitleID == "auto", !player.textTracks.isEmpty, catalogRequest != nil {
                if subtitlesEnabled {
                    let language = UserDefaults.standard.string(forKey: "player.subtitleLanguage.primary") ?? "en"
                    if let track = player.textTracks.first(where: { ($0.language ?? "").hasPrefix(language) }) { selectSubtitle(track.trackId) }
                } else { selectSubtitle(nil) }
            }
            if selectedSubtitleID == "auto", !player.textTracks.isEmpty,
               MACaptionAppearanceGetDisplayType(.user) == .alwaysOn {
                let languages = (MACaptionAppearanceCopySelectedLanguages(.user).takeRetainedValue() as? [String]) ?? Locale.preferredLanguages
                if let track = player.textTracks.first(where: { track in languages.contains { (track.language ?? "").hasPrefix(String($0.prefix(2))) } }) {
                    player.selectTextTracks([track]); selectedSubtitleID = track.trackId; subtitleName = track.trackName
                }
            }
            if resumed, !openingCatchupSeek, player.state == .stopped, duration > 0, max(previous, position) >= duration - 2 { ended = true; position = duration }
        }
        if catchup != nil, resumed, position >= duration, duration > 0 {
            position = duration; ended = true
            nativePlayer.pause(); player.pause()
        }
        let caption = useNative || !externalRenderedByVLC ? captionIndex.text(at: position - subtitleDelay) : ""
        if subtitleText != caption { subtitleText = caption }
        let now = ProcessInfo.processInfo.systemUptime
        lifecycle = failure != nil ? .failed : opening ? .preparing : buffering ? .buffering : playing ? .playing : .paused
        if let measured = speedMeter.sample(mediaTime: position, uptime: now, requestedRate: Double(requestedRate), stable: playing && !buffering && !opening && !casting) {
            effectiveRate = measured
            diagnostics?.event("effective_rate", ["requested": Double(requestedRate), "measured": measured])
            speedMismatchWindows = abs(measured - Double(requestedRate)) > Double(requestedRate) * 0.1 ? speedMismatchWindows + 1 : 0
            if speedMismatchWindows >= 2, requestedRate > 1, reportedRateLimitations.insert(requestedRate).inserted {
                notice = "This source is advancing at " + String(format: "%.2g×", measured) + ". It may not sustain the selected speed."
            }
        }
        if now - lastCheckpoint >= checkpointInterval || (ended && !savedCompletion) { persist() }
        pipAdapter?.clock.update(position: position, duration: duration, playing: playing)
        if Int(position) != lastPersistedSecond { lastPersistedSecond = Int(position); updateNowPlaying() }
    }
    private func restorePosition() async {
        let token = generation
        resumed = true
        let saved = resumePlayback ? (pendingResume ?? catalogRequest.flatMap { library?.resumePosition(for: $0) } ?? VelagramStore.shared.progress[progressID]?.position ?? 0) : 0
        pendingResume = nil
        if saved > 0, saved < duration - 2 {
            await nativePlayer.seek(to: CMTime(seconds: saved, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            guard !stopped, generation == token else { return }
            position = saved; lastPersistedSecond = Int(saved)
        }
    }
    private func loadNativeTracks() async {
        let token = generation
        guard let item = nativePlayer.currentItem else { return }; nativeTracksLoaded = true
        let audio = try? await item.asset.loadMediaSelectionGroup(for: .audible)
        let text = try? await item.asset.loadMediaSelectionGroup(for: .legible)
        guard !stopped, generation == token, nativePlayer.currentItem === item else { return }
        nativeAudioGroup = audio; nativeTextGroup = text
        if catalogRequest != nil, let group = nativeAudioGroup {
            let language = UserDefaults.standard.string(forKey: "player.audioLanguage") ?? "en"
            if let option = group.options.first(where: { SubtitleLanguage.canonicalCode($0.extendedLanguageTag ?? $0.locale?.language.languageCode?.identifier) == SubtitleLanguage.canonicalCode(language) }) { item.select(option, in: group) }
        }
        if UserDefaults.standard.string(forKey: subtitlePreferenceKey) == "off", let group = nativeTextGroup {
            item.select(nil, in: group); subtitleName = "Off"; selectedSubtitleID = "off"
        } else if !externalCues.isEmpty, let group = nativeTextGroup { item.select(nil, in: group) }
        else if catalogRequest != nil, let group = nativeTextGroup {
            let language = UserDefaults.standard.string(forKey: "player.subtitleLanguage.primary") ?? "en"
            if !subtitlesEnabled { item.select(nil, in: group); selectedSubtitleID = "off"; subtitleName = "Off" }
            else if let option = group.options.first(where: { ($0.extendedLanguageTag ?? $0.locale?.language.languageCode?.identifier ?? "").hasPrefix(language) }) {
                item.select(option, in: group); selectedSubtitleID = "preferred"; subtitleName = option.displayName
            }
        }
        refreshNativeTracks()
    }
    private func loadPreferredSubtitles(environment: AppEnvironment) async {
        let token = generation
        guard let original = catalogRequest, subtitlesEnabled else { return }
        let request = await environment.canonicalPlaybackRequest(for: original)
        guard !Task.isCancelled, !stopped, generation == token else { return }
        let settings = [("subdl", "subdl"), ("wizdom", "wizdom"), ("ktuvit", "ktuvit"), ("external-stream-subtitles", "externalStreams")]
        let enabled = Set(settings.filter { UserDefaults.standard.object(forKey: "subtitle.provider.\($0.1).enabled") as? Bool ?? true }.map(\.0))
        let lookup = request.subtitleLookupRequest ?? SubtitleLookupRequest(kind: request.media.kind, imdbID: "", seasonNumber: request.episode?.seasonNumber, episodeNumber: request.episode?.number, title: request.media.title)
        let sources = await environment.subtitleRegistry.subtitles(for: lookup, fallbackTMDbID: request.media.tmdbID, enabledProviderIDs: enabled)
        guard !Task.isCancelled, !stopped, generation == token, selectedSubtitleID == "auto" || selectedSubtitleID == "preferred" else { return }
        let saved = library?.subtitleSelectionPreference(for: original)
        let primary = UserDefaults.standard.string(forKey: "player.subtitleLanguage.primary") ?? "en"
        let secondary = UserDefaults.standard.string(forKey: "player.subtitleLanguage.secondary") ?? ""
        let preferred = sources.first(where: { source in saved.map { source.matchesSyncKey($0.baseSubtitleKey) } ?? false })
            ?? SubtitleSource.firstAlphabetically(matching: primary, in: sources)
            ?? SubtitleSource.firstAlphabetically(matching: secondary, in: sources)
        guard let source = preferred else { return }
        do {
            var resource = URLRequest(url: source.url)
            source.headers.forEach { resource.setValue($0.value, forHTTPHeaderField: $0.key) }
            let response = try await SubtitleResourceRetry.load(request: resource, client: HTTPClient())
            let cues = try SubtitleParser.cues(from: response.data, languageCode: source.languageCode)
            guard !Task.isCancelled, !stopped, generation == token, selectedSubtitleID == "auto" || selectedSubtitleID == "preferred" else { return }
            setExternalSubtitles(SubtitleDirectionFormatter.normalizedCues(cues, languageCode: source.languageCode), name: source.label, source: source)
        } catch { /* Subtitle availability must not prevent video playback. */ }
    }
    private var subtitlesEnabled: Bool {
        if let catalogRequest, let saved = library?.subtitleVisibilityPreference(for: catalogRequest) { return saved }
        return UserDefaults.standard.object(forKey: "player.subtitlesEnabledByDefault") as? Bool ?? true
    }
    private func refreshNativeTracks() {
        guard let item = nativePlayer.currentItem else { return }
        recordNativeSubtitleSelection()
        audioTracks = nativeAudioGroup.map { group in group.options.enumerated().map { index, option in
            PlayerTrackChoice(id: String(index), name: option.displayName, selected: item.currentMediaSelection.selectedMediaOption(in: group) == option)
        } } ?? []
        textTracks = nativeTextGroup.map { group in group.options.enumerated().map { index, option in
            PlayerTrackChoice(id: String(index), name: option.displayName, selected: externalCues.isEmpty && item.currentMediaSelection.selectedMediaOption(in: group) == option)
        } } ?? []
    }
    func selectAudio(_ id: String) {
        guard !stopped else { return }
        if useNative, let group = nativeAudioGroup, let index = Int(id), group.options.indices.contains(index) { nativePlayer.currentItem?.select(group.options[index], in: group); refreshNativeTracks() }
        else if let index = player.audioTracks.firstIndex(where: { $0.trackId == id }) { player.selectTrack(at: index, type: .audio) }
    }
    func selectSubtitle(_ id: String?) {
        guard !stopped else { return }
        nativeSubtitleTimingTask?.cancel(); nativeSubtitleTimingTask = nil
        nativeSubtitleTask?.cancel(); nativeSubtitleTask = nil
        nativeSubtitleError = nil
        if rememberPlayback, let catalogRequest { library?.updateSubtitleVisibilityPreference(id != nil, for: catalogRequest) }
        embeddedTextID = nil; embeddedTrackIndex = nil
        externalCues = []; externalSubtitleSource = nil; subtitleText = ""; selectedSubtitleID = id ?? "off"
        if useNative, let group = nativeTextGroup {
            let option = id.flatMap(Int.init).flatMap { group.options.indices.contains($0) ? group.options[$0] : nil }
            nativePlayer.currentItem?.select(option, in: group); subtitleName = option?.displayName ?? "Off"; refreshNativeTracks()
        } else {
            if let id, let track = player.textTracks.first(where: { $0.trackId == id }) { player.selectTextTracks([track]); subtitleName = track.trackName }
            else { player.deselectAllTextTracks(); subtitleName = "Off" }
        }
    }
    func setExternalSubtitles(_ cues: [SubtitleCue], name: String, source: SubtitleSource? = nil) {
        guard !stopped else { return }
        if useNative, supportsNativeSubtitleInjection {
            let track = source ?? SubtitleSource(providerID: "local", providerName: "Files", label: name,
                                                url: URL(fileURLWithPath: "/" + name),
                                                stableKey: "import:" + UUID().uuidString)
            let networkHost = airPlayAttempted ? LocalNetworkAddress.wifiIPv4() : nil
            installNativeSubtitle(HLSSubtitleRendition(subtitle: track, cues: cues), networkHost: networkHost)
            return
        }
        showSubtitleOverlay(cues, name: name, source: source)
    }

    private func showSubtitleOverlay(_ cues: [SubtitleCue], name: String, source: SubtitleSource?) {
        selectSubtitle(nil); externalCues = cues; selectedSubtitleID = "external"; subtitleName = name
        externalSubtitleSource = source
        if rememberPlayback, let source, let catalogRequest {
            let previous = library?.subtitleSelectionPreference(for: catalogRequest)
            library?.updateSubtitleSelectionPreference(SubtitleSelectionPreference(baseSubtitleKey: source.syncKey,
                syncVersionID: previous.flatMap { source.matchesSyncKey($0.baseSubtitleKey) ? $0.syncVersionID : nil }), for: catalogRequest)
        }
        if let source, let catalogRequest, let preference = library?.subtitleSelectionPreference(for: catalogRequest),
           source.matchesSyncKey(preference.baseSubtitleKey), let versionID = preference.syncVersionID,
           let version = library?.subtitleSyncVersions(for: catalogRequest).first(where: { $0.id == versionID }) {
            subtitleDelay = version.offset; applyTiming()
        }
        if rememberPlayback, let catalogRequest { library?.updateSubtitleVisibilityPreference(true, for: catalogRequest) }
        externalRenderedByVLC = false
        // Parsed text uses the same device-styled overlay for both engines.
        // VLC's CoreText renderer can retain embedded placement/style instead.

    }
    func importSubtitle(_ source: URL) throws {
        guard !stopped else { throw CancellationError() }
        let access = source.startAccessingSecurityScopedResource(); defer { if access { source.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: source)
        do { setExternalSubtitles(try SubtitleParser.cues(from: data), name: source.lastPathComponent) }
        catch {
            guard !useNative else { throw error }
            let target = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + source.pathExtension)
            try data.write(to: target)
            guard player.addPlaybackSlave(target, type: .subtitle, enforce: true) == 0 else { throw error }
            subtitleName = source.lastPathComponent
        }
    }
    func pause() {
        guard !stopped else { return }; speedMeter.reset(); effectiveRate = nil
        userPaused = true; diagnostics?.event("pause")
        // A latched boost belongs to the playback session, not the current
        // play/pause interval. Only an unlatched hold ends on pause.
        releaseTemporarySpeed()
        if casting { GoogleCastPlayback.shared.client?.pause() }
        else if useNative { nativePlayer.pause() } else { player.pause() }
        playing = false; persist(); updateNowPlaying()
    }
    func play() {
        guard !stopped else { return }; speedMeter.reset(); effectiveRate = nil
        userPaused = false; lastAdvance = ProcessInfo.processInfo.systemUptime; diagnostics?.event("play")
        if casting { GoogleCastPlayback.shared.client?.play() }
        else if useNative { nativePlayer.playImmediately(atRate: requestedRate) } else { player.play(); requestVLCRate(requestedRate) }
        playing = true; updateNowPlaying()
    }
    func toggle() { playing ? pause() : play() }
    func seek(_ seconds: Double) {
        guard !stopped, duration > 0, seconds.isFinite else { return }
        speedMeter.reset(); effectiveRate = nil; lifecycle = .seeking
        let target = min(duration, max(0, seconds)); position = target
        lastAdvance = ProcessInfo.processInfo.systemUptime; diagnostics?.event("seek", ["target_seconds": target])
        if casting { let options = GCKMediaSeekOptions(); options.interval = target; GoogleCastPlayback.shared.client?.seek(with: options) }
        else if !useNative, let request = catchup?.catchupPlayback(at: target) {
            // The provider does not honor VLC's seeks on this TS response. Open
            // the requested archive timestamp and translate its clock back to
            // the full program timeline, including while the new feed opens.
            let fitMode = player.videoFitMode
            let retirement = VLCSessionLifetime.retire(player)
            vlcEvents?.session = nil; vlcEvents = nil
            catchupSwitchTask?.cancel()
            let replacement = VLCMediaPlayer()
            player = replacement; player.videoFitMode = fitMode
            catchupOffset = request.offset; position = request.offset
            catchupClock = CatchupPlaybackClock(position: request.offset, uptime: ProcessInfo.processInfo.systemUptime)
            openingCatchupSeek = true; opening = true; buffering = true; ended = false
            playbackURL = request.url
            diagnostics?.event("catchup_seek_request", ["offset_seconds": request.offset])
            catchupSwitchTask = Task { [weak self] in
                await retirement.value
                guard let self, !Task.isCancelled, !self.stopped, self.player === replacement else { return }
                do { try await self.openVLC(request.url) }
                catch {
                    guard !Task.isCancelled, !self.stopped, self.player === replacement else { return }
                    self.openingCatchupSeek = false; self.opening = false; self.failure = error.localizedDescription
                }
            }
        }
        else if useNative { nativePlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        else if catchup != nil { player.time = VLCTime(int: Int32(min(Double(Int32.max), target * 1000))) }
        else { player.position = target / duration }
        persist(); updateNowPlaying()
    }
    func setRate(_ value: Float) {
        guard !stopped, value.isFinite, value > 0 else { return }
        speedMeter.reset(); effectiveRate = nil
        endTemporarySpeed(restoreRate: useNative); rate = value; speedMismatchWindows = 0
        if rememberPlayback, let catalogRequest { library?.updatePlaybackRate(Double(value), for: catalogRequest) }
        if casting { GoogleCastPlayback.shared.client?.setPlaybackRate(value) }
        else if useNative { applyNativePlaybackRate() } else { requestVLCRate(value) }
        var values = UserDefaults.standard.dictionary(forKey: "velagram.telegram.playbackRates") as? [String: Double] ?? [:]
        values[rateKey] = Double(value); if rememberPlayback { UserDefaults.standard.set(values, forKey: "velagram.telegram.playbackRates") }
        updateNowPlaying()
    }
    func beginTemporarySpeed() {
        guard !stopped, playing, !temporaryRate, !casting else { return }; temporaryRate = true
        speedMeter.reset(); effectiveRate = nil
        diagnostics?.event("temporary_rate_start")
        if useNative { applyNativePlaybackRate() } else { requestVLCRate(2) }
        updateNowPlaying()
    }
    func toggleSpeedLock() {
        guard !stopped, playing, !casting else { return }
        if speedLocked || rate == 2 {
            endTemporarySpeed()
            if rate == 2 { setRate(1) }
        } else if temporaryRate {
            speedLocked = true
        }
    }
    func releaseTemporarySpeed() {
        if !speedLocked { endTemporarySpeed() }
    }
    func endTemporarySpeed(restoreRate: Bool = true) {
        speedLocked = false
        guard temporaryRate else { return }; temporaryRate = false
        speedMeter.reset(); effectiveRate = nil
        diagnostics?.event("temporary_rate_end", ["rate": Double(rate), "restored": restoreRate ? 1 : 0])
        if useNative { applyNativePlaybackRate() }
        else if restoreRate {
            requestVLCRate(rate)
        }
        updateNowPlaying()
    }
    private func requestVLCRate(_ value: Float) {
        guard !stopped else { return }
        let now = ProcessInfo.processInfo.systemUptime
        pendingRateChange = (value, now)
        diagnostics?.event("rate_requested", ["rate": Double(value)])
        speedMeter.reset(); effectiveRate = nil
        engine.applyRate(value)
    }
    func rateDidChange(_ value: Float, at observedTime: TimeInterval) {
        guard !stopped else { return }
        appliedRate = value
        var metrics: [String: Double] = ["rate": Double(value)]
        if let pending = pendingRateChange, abs(pending.rate - value) < 0.01 {
            metrics["latency_seconds"] = max(0, observedTime - pending.time)
            pendingRateChange = nil
        }
        diagnostics?.event("rate_applied", metrics)
    }
    func engineStateDidChange(_ state: VLCMediaPlayerState) {
        guard !stopped else { return }
        if state == .playing {
            if userPaused, !openingCatchupSeek { player.pause(); return }
            if !vlcWasPlaying { requestVLCRate(requestedRate) }
            vlcWasPlaying = true
        } else {
            vlcWasPlaying = false; speedMeter.reset(); effectiveRate = nil
            // play() can be issued before VLC acknowledges an earlier pause().
            // Reconcile the acknowledged state with the latest user intent.
            if state == .paused, !userPaused, !casting, resumed { player.play() }
        }
    }
    func bufferingDidChange(_ value: Bool) {
        guard !stopped else { return }
        // VLC also reports read-ahead fill while media time keeps advancing.
        // Classify an actual stall in update(), rather than discarding a stable
        // speed window on every transient cache-fill notification.
        engineBuffering = value
        if opening, buffering != value { buffering = value }
        if !value, player.state == .playing, abs(player.rate - requestedRate) > 0.01 { requestVLCRate(requestedRate) }
    }
    func applyTiming() {
        guard !stopped else { return }
        player.currentAudioPlaybackDelay = Int(audioDelay * 1_000_000)
        player.currentVideoSubTitleDelay = Int(subtitleDelay * 1_000_000)
        if let rendition = nativeSubtitleSelection {
            nativeSubtitleTimingTask?.cancel()
            nativeSubtitleTimingTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                guard let self, !stopped, let group = nativeTextGroup else { return }
                let selection = nativePlayer.currentItem?.currentMediaSelection.selectedMediaOption(in: group)
                nativeSubtitleTimingTask = nil
                let host = (playbackURL?.host).flatMap { $0 == "127.0.0.1" ? nil : $0 }
                installNativeSubtitle(rendition, select: selection != nil && selection == nativeSubtitleOption, networkHost: host)
            }
        }
        if rememberPlayback { UserDefaults.standard.set(["audio": audioDelay, "subtitle": subtitleDelay], forKey: "velagram.telegram.timing.\(progressID)") }
    }
    private var checkpointInterval: TimeInterval {
        let configured = UserDefaults.standard.double(forKey: "player.progressCheckpointSeconds")
        return configured.isFinite && configured > 0 ? min(20, max(10, configured)) : 15
    }
    func persist() {
        lastCheckpoint = ProcessInfo.processInfo.systemUptime; savedCompletion = ended
        guard rememberPlayback, resumed, duration > 0, position.isFinite else { return }
        VelagramStore.shared.saveProgress(progressID, position: position, duration: duration)
        recordCatalogProgress(position: position, duration: duration)
    }
    func recordCatalogProgress(position: Double, duration: Double) {
        guard rememberPlayback, duration > 0, duration.isFinite, position.isFinite else { return }
        if let catalogRequest, position > 0, lastSourceHistoryID == nil {
            let saved = TelegramDownloads.shared.saved.first { $0.media.id == current.id }
            let identity = sourceHistoryID ?? saved?.sourceID.map { "web:" + $0 }
                ?? TelegramReleaseGroup.group([current]).first.map { "telegram:" + $0.id }
            if let identity, identity != lastSourceHistoryID { library?.recordPlayedSource(identity, for: catalogRequest); lastSourceHistoryID = identity }
        }
        if let catalogRequest, !catalogCompleted {
            if PlaybackCompletionPolicy.shouldFinishEpisodeOnExit(request: catalogRequest, position: position, duration: duration, knownEndCreditsStart: skipSegments.first(where: { $0.kind == .outro })?.start) {
                finishCatalogPlayback()
            } else { library?.updateProgress(request: catalogRequest, position: position, duration: duration) }
        }
    }
    func finishCatalogPlayback() {
        guard rememberPlayback, let catalogRequest, !catalogCompleted else { return }
        catalogCompleted = true
        library?.markFinished(request: catalogRequest, nextRequest: nextCatalogRequest)
    }
    func prepareForNextCatalogEpisode() -> PlaybackRequest? {
        guard let nextCatalogRequest else { return nil }
        finishCatalogPlayback()
        if casting { GoogleCastPlayback.shared.client?.stop(); casting = false }
        stop()
        nativePlayer.replaceCurrentItem(with: nil)
        return nextCatalogRequest
    }
    func playQueueNext() async {
        guard !stopped, catalogRequest == nil, let next else { return }
        stop()
        let switchGeneration = generation
        await retirementTask?.value
        guard generation == switchGeneration, !Task.isCancelled else { return }
        current = next
        await start()
    }
    func prepareNetworkURL() async throws -> URL {
        let token = generation
        guard !stopped else { throw CancellationError() }
        if let remote = current.remoteURL, !remote.isFileURL { return remote }
        if let networkURL { return networkURL }
        let stream = try TelegramStreamServer(transport: store.transport, media: current, networkSharing: true, localFile: TelegramDownloads.shared.local(current))
        let url = try await stream.start(filename: current.name)
        guard !stopped, generation == token, !Task.isCancelled else { stream.stop(); throw CancellationError() }
        networkServer = stream; networkURL = url
        return url
    }
    func prepareAirPlay() async {
        let token = generation
        airPlayAttempted = true
        guard useNative else { return }
        if let rendition = nativeSubtitleSelection, let group = nativeTextGroup {
            guard let host = LocalNetworkAddress.wifiIPv4() else {
                notice = "Connect this device and your TV to the same Wi-Fi network."
                return
            }
            guard playbackURL?.host != host else { return }
            let selection = nativePlayer.currentItem?.currentMediaSelection.selectedMediaOption(in: group)
            installNativeSubtitle(rendition, select: selection != nil && selection == nativeSubtitleOption, networkHost: host)
            return
        }
        do {
            let url = try await prepareNetworkURL()
            guard !stopped, generation == token, url != playbackURL else { return }
            pendingResume = position; resumed = false; playbackURL = url; openNative(url, autoplay: playing && !casting)
        } catch { if !stopped, generation == token { notice = error.localizedDescription } }
    }
    private func configureCasting() {
        let cast = GoogleCastPlayback.shared
        cast.prepare = { [weak self] in
            guard let self, !self.stopped else { throw AppError.noStream }
            let token = self.generation
            let url = try await self.prepareNetworkURL()
            try Task.checkCancellation()
            guard !self.stopped, self.generation == token else { throw CancellationError() }
            GoogleCastPlayback.shared.retain(self.networkServer)
            let progressID = self.progressID; let request = self.catalogRequest; let library = self.library
            let nextRequest = self.nextCatalogRequest
            let credits = self.skipSegments.first(where: { $0.kind == .outro })?.start
            var completed = self.catalogCompleted
            let remember = self.rememberPlayback
            GoogleCastPlayback.shared.onProgress = { [weak library] position, duration in
                guard remember, duration > 0, duration.isFinite, position.isFinite else { return }
                VelagramStore.shared.saveProgress(progressID, position: position, duration: duration)
                if let request, !completed {
                    if PlaybackCompletionPolicy.shouldFinishEpisodeOnExit(request: request, position: position, duration: duration, knownEndCreditsStart: credits) {
                        completed = true; library?.markFinished(request: request, nextRequest: nextRequest)
                    } else { library?.updateProgress(request: request, position: position, duration: duration) }
                }
            }
            var payload = CastPlaybackPayload(url: url, title: self.catalogRequest?.displayTitle ?? self.current.title,
                mimeType: self.current.mimeType.isEmpty ? "video/mp4" : self.current.mimeType, position: self.position, duration: self.duration)
            let hasSelectedNativeSubtitle = self.nativeTextGroup.flatMap {
                self.nativePlayer.currentItem?.currentMediaSelection.selectedMediaOption(in: $0)
            }.map { $0 == self.nativeSubtitleOption } ?? false
            let cues = hasSelectedNativeSubtitle ? self.nativeSubtitleSelection?.cues ?? [] : self.externalCues
            if !cues.isEmpty {
                payload.subtitleURL = self.networkServer?.addResource(name: "subtitles.vtt",
                    data: CaptionTimeline.webVTT(cues, delay: self.subtitleDelay), mimeType: "text/vtt")
            }
            return payload
        }
        cast.onStarted = { [weak self] in guard let self, !self.stopped else { return }; self.endTemporarySpeed(); self.nativePlayer.pause(); self.player.pause(); self.casting = true; self.opening = false }
        cast.onEnded = { [weak self] in
            guard let self, !self.stopped, self.casting else { return }; self.casting = false
            self.networkServer = nil; self.networkURL = nil; self.airPlayAttempted = false
            if self.useNative, let original = self.originalURL, self.playbackURL != original {
                self.pendingResume = self.position; self.resumed = false; self.playbackURL = original; self.openNative(original)
            } else { self.seek(self.position); self.play() }
        }
        cast.onFailure = { [weak self] message in guard let self, !self.stopped else { return }; self.notice = message }
    }
    func stop() {
        presentationTask?.cancel(); presentationTask = nil
        nativePiPInProgress = false
        TelegramPlaybackOwnership.release(self)
        // Even a repeated close invalidates queued starts/source switches.
        generation = UUID()
        guard !stopped else {
            if lifecycle == .preparing { lifecycle = .stopping }
            return
        }
        nowPlayingArtworkTask?.cancel(); nowPlayingArtworkTask = nil
        nowPlayingArtworkGeneration = UUID(); nowPlayingArtwork = nil
        subtitleDiscoveryTask?.cancel(); subtitleDiscoveryTask = nil
        nativeSubtitleTimingTask?.cancel(); nativeSubtitleTimingTask = nil
        nativeSubtitleTask?.cancel(); nativeSubtitleTask = nil; nativeSubtitleServer = nil; nativeSubtitleSelection = nil; nativeSubtitleOption = nil; nativeSubtitleVideoServer = nil; nativeSubtitleVideoHost = nil
        metricsTask?.cancel(); metricsTask = nil; diagnostics?.event("stop", ["position": position])
        lifecycle = .stopping
        // Native playback pauses synchronously below. VLC's stop is deferred
        // to avoid blocking UIKit; silence it before handing off to a successor.
        player.audio?.isMuted = true
        endTemporarySpeed(); stopped = true; persist(); nativePlayer.pause(); nativePlayer.replaceCurrentItem(with: nil)
        retainedNativeControls?.player = nil
        retainedNativeControls?.onControlsVisibilityChange = nil
        retainedNativeControls?.onManualVideoTap = nil
        playing = false; speedMeter.reset(); effectiveRate = nil
        catchupSwitchTask?.cancel(); catchupSwitchTask = nil
        pipController?.stopPictureInPicture(); pipController = nil
        vlcEvents?.session = nil; vlcEvents = nil; pipAdapter?.session = nil
        let lease = cacheLease; cacheLease = nil
        let owner = audioOwner; audioOwner = nil
        let keepAudioActive = casting
        let retirement = VLCSessionLifetime.retire(player)
        retirementTask = Task { [weak self] in
            await retirement.value
            lease?.release()
            if let owner, !keepAudioActive { await PlaybackAudioSession.shared.deactivate(owner: owner) }
            guard let self, self.stopped, self.lifecycle != .preparing else { return }
            self.lifecycle = .stopped
        }
        server?.stop(); server = nil
        if !casting { networkServer?.stop() }; networkServer = nil
        GoogleCastPlayback.shared.clear()
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }; notificationTokens = []
        for (command, target) in remoteTargets { command.removeTarget(target) }; remoteTargets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        UIApplication.shared.isIdleTimerDisabled = previousIdleDisabled
        AppOrientationController.shared.endPlayback()
    }
    func handleScenePhase(_ phase: ScenePhase) {
        if phase == .active {
            if speedLocked || useNative {
                if useNative {
                    applyNativePlaybackRate()
                } else if playing { requestVLCRate(requestedRate) }
            }
            return
        }
        // Backgrounding is not dismissal: PiP and a paused player both need
        // their media, stream server, controls, and latched speed to survive.
        releaseTemporarySpeed()
        checkpointForBackground()
    }
    func checkpointForBackground() {
        persist()
        let background = UIApplication.shared.beginBackgroundTask(withName: "Playback progress")
        Task {
            await VelagramStore.shared.flushPlaybackProgress()
            await library?.flushPlaybackProgress()
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
    }
    func close() async {
        stop()
        await retirementTask?.value
        await VelagramStore.shared.flushPlaybackProgress()
        await library?.flushPlaybackProgress()
    }
    private func installSystemControls() {
        guard notificationTokens.isEmpty else { return }
        notificationTokens.append(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, self.nativeSubtitleSelection != nil,
                      let item = note.object as? AVPlayerItem, item === self.nativePlayer.currentItem else { return }
                self.refreshNativeTracks()
            }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.diagnostics?.event("audio_interruption", ["type": Double(raw ?? 0), "options": Double(options)])
                if raw == AVAudioSession.InterruptionType.began.rawValue { self.interruptionWasPlaying = self.playing; self.pause() }
                else if self.interruptionWasPlaying, AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) { self.play() }
            }
        })
        notificationTokens.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in self?.diagnostics?.event("audio_route_change", ["reason": Double(reason ?? 0)]) }
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { Task { @MainActor [weak self] in self?.pause() } }
        })
        let commands = MPRemoteCommandCenter.shared()
        remoteTargets.append((commands.playCommand, commands.playCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in self?.play() }; return .success }))
        remoteTargets.append((commands.pauseCommand, commands.pauseCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in self?.pause() }; return .success }))
        remoteTargets.append((commands.togglePlayPauseCommand, commands.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in self?.toggle() }; return .success }))
        remoteTargets.append((commands.changePlaybackPositionCommand, commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor [weak self] in self?.seek(position) }; return .success
        }))
        commands.skipForwardCommand.preferredIntervals = [15]; commands.skipBackwardCommand.preferredIntervals = [15]
        remoteTargets.append((commands.skipForwardCommand, commands.skipForwardCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in guard let self else { return }; self.seek(self.position + 15) }; return .success }))
        remoteTargets.append((commands.skipBackwardCommand, commands.skipBackwardCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in guard let self else { return }; self.seek(self.position - 15) }; return .success }))
    }
    private func configureNowPlayingArtwork(environment: AppEnvironment?) {
        nowPlayingArtworkTask?.cancel()
        let generation = UUID(); nowPlayingArtworkGeneration = generation
        nowPlayingArtwork = nil
        let downloads = TelegramDownloads.shared
        let record = catalogRequest.flatMap { downloads.available(for: $0).first }
            ?? downloads.saved.first { OfflineLibraryIndex.sameRelease($0.media, current) }
        let poster = record?.artworkURL.flatMap { UIImage(contentsOfFile: $0.path) }
        let thumbnail = current.thumbnailFileID.flatMap { store.thumbnails[$0] }.flatMap { UIImage(contentsOfFile: $0) }
        if let image = poster ?? thumbnail { nowPlayingArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image } }
        updateNowPlaying()
        guard poster == nil, let posterURL = catalogRequest?.media.posterURL ?? record?.catalogMedia?.posterURL ?? catchup?.logo else { return }
        nowPlayingArtworkTask = Task { [weak self] in
            do {
                let image: UIImage
                if let environment { image = try await environment.cachedImage(for: posterURL) }
                else {
                    let data = try await TMDBClient().imageData(for: posterURL)
                    guard let decoded = UIImage(data: data) else { return }
                    image = decoded
                }
                try Task.checkCancellation()
                guard let self, !self.stopped, self.nowPlayingArtworkGeneration == generation else { return }
                self.nowPlayingArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.updateNowPlaying()
            } catch { }
        }
    }
    private func updateNowPlaying() {
        guard !stopped else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: catalogRequest?.nowPlayingTitle ?? current.title,
            MPMediaItemPropertyPlaybackDuration: duration, MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? requestedRate : 0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue]
        if let subtitle = catalogRequest?.nowPlayingSubtitle { info[MPMediaItemPropertyArtist] = subtitle }
        if let nowPlayingArtwork { info[MPMediaItemPropertyArtwork] = nowPlayingArtwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

enum CaptionTimeline {
    static func text(at time: Double, cues: [SubtitleCue]) -> String {
        guard time.isFinite, !cues.isEmpty else { return "" }
        var low = 0, high = cues.count
        while low < high { let middle = (low + high) / 2; if cues[middle].startTime <= time { low = middle + 1 } else { high = middle } }
        // Future cues are excluded; retain older long-running captions even
        // when many shorter dialogue cues overlap them.
        return cues[..<low].filter { $0.endTime > time }.map(\.text).joined(separator: "\n")
    }
    static func timestamp(_ seconds: Double) -> String {
        let value = seconds.isFinite ? max(0, Int(seconds)) : 0
        return value >= 3600 ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) : String(format: "%d:%02d", value / 60, value % 60)
    }
    static func webVTT(_ cues: [SubtitleCue], delay: Double) -> Data {
        func time(_ seconds: Double) -> String {
            let ms = max(0, Int(seconds * 1000)); return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        return Data(("WEBVTT\n\n" + cues.map { "\(time($0.startTime + delay)) --> \(time($0.endTime + delay))\n\($0.text)\n" }.joined(separator: "\n")).utf8)
    }
}

struct TelegramPlayerView: View {
    @EnvironmentObject private var environment: AppEnvironment
    var onPlaybackEnded: (() -> Void)?
    @Environment(\.advanceScanner) private var advanceScanner
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var gestureLevels = PlayerGestureLevels()
    @State private var speedIndicatorVisible = false
    @State private var speedIndicatorValue = 2
    @State private var speedIndicatorDismissal: UUID?
    @State private var speedDragProgress: CGFloat = 0
    @State private var speedHolding = false
    @State private var speedSwipeCommitted = false
    @State private var advancingEpisode = false
    @State private var nextSourcesRequest: PlaybackRequest?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var session: TelegramPlayerSession
    @State private var actionVisibility = PlaybackActionVisibility()
    @State private var controlsVisible = true
    @State private var controlsLocked = false
    @State private var seeking = false
    @State private var seekPosition: Double = 0
    @State private var settings = false
    @State private var subtitlePicker = false
    @State private var feedback: String?
    @State private var interaction = UUID()
    @State private var captionStyle = SystemCaptionStyle.current()
    init(session: TelegramPlayerSession) {
        onPlaybackEnded = nil
        _session = State(initialValue: session)
    }
    init(media: TelegramMedia, store: TelegramStore, queue: [TelegramMedia] = [], catalogRequest: PlaybackRequest? = nil, library: LibraryStore? = nil, rememberPlayback: Bool = true, headers: [String: String] = [:], sourceHistoryID: String? = nil, nextCatalogRequest: PlaybackRequest? = nil, catchup: LiveChannel? = nil, resumePlayback: Bool = true, onPlaybackEnded: (() -> Void)? = nil) {
        let session = TelegramPlayerSession(media: media, store: store, queue: queue, catalogRequest: catalogRequest, library: library, rememberPlayback: rememberPlayback)
        self.onPlaybackEnded = onPlaybackEnded
        session.catchup = catchup
        session.resumePlayback = resumePlayback
        session.sourceHistoryID = sourceHistoryID
        session.sourceHeaders = headers
        session.nextCatalogRequest = nextCatalogRequest
        _session = State(initialValue: session)
    }
    var body: some View {
        let native = session.useNative
        GeometryReader { geometry in
            let safeInsets = UIEdgeInsets(top: max(geometry.safeAreaInsets.top, viewportInsets.top),
                                          left: max(geometry.safeAreaInsets.leading, viewportInsets.left),
                                          bottom: max(geometry.safeAreaInsets.bottom, viewportInsets.bottom),
                                          right: max(geometry.safeAreaInsets.trailing, viewportInsets.right))
            ZStack {
                Color.black.ignoresSafeArea()
                if native {
                    TelegramNativePlayerController(session: session, onDoubleTap: doubleTap, onHold: hold, onTap: {}, onHoldDrag: speedDrag, onHoldSwipe: speedSwipe, onLevelChange: adjustLevel, canAdjustLevels: !controlsLocked && !session.casting, onManualVideoTap: { actionVisibility.manualTap(controlsWereVisible: $0) }, onControlsVisibilityChange: { controlsVisible = $0 })
                        .ignoresSafeArea()
                } else {
                    TelegramVideoSurface(session: session).id(ObjectIdentifier(session.player))
                        .frame(width: geometry.size.width, height: geometry.size.height)
                    PlayerGestureSurface(onTap: toggleControls, onDoubleTap: doubleTap, onHold: hold, onZoom: { session.fitToFill = $0; touch() }, onHoldDrag: speedDrag, onHoldSwipe: speedSwipe, onLevelChange: adjustLevel, canAdjustLevels: !controlsLocked && !session.casting, levelRegion: PlayerGestureRegion.frame(viewport: geometry.size, video: session.videoDimensions, fill: session.fitToFill)).ignoresSafeArea()
                }
                ZStack {
                    if !session.subtitleText.isEmpty {
                        VStack { Spacer(); DeviceCaptionOverlay(text: session.subtitleText, style: captionStyle.sized(for: videoFrame(in: geometry.size)))
                            .frame(maxWidth: min(800, geometry.size.width * 0.88)).fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color(uiColor: captionStyle.window), in: RoundedRectangle(cornerRadius: 5))
                            .padding(.bottom, captionBottom(in: geometry.size))
                        }.allowsHitTesting(false)
                    }
                    if session.casting {
                        VStack(spacing: 14) { Image(systemName: "tv.fill").font(.system(size: 54)); Text("Playing on your Cast device").font(.headline) }.foregroundStyle(.white).allowsHitTesting(false)
                    }
                    if !native, controlsVisible, !controlsLocked {
                        VStack(spacing: 0) {
                            header.padding(.top, safeInsets.top + 12)
                                .padding(.horizontal, max(safeInsets.left, safeInsets.right) + 24)
                            Spacer()
                            Group {
                                HStack(spacing: geometry.size.width > 600 ? 70 : 40) {
                                    transportButton("gobackward.15", label: "Back 15 seconds") { session.seek(session.position - 15); showFeedback("−15 seconds") }
                                    Image(systemName: session.playing ? "pause.fill" : "play.fill")
                                        .font(.system(size: 38, weight: .semibold)).frame(width: 88, height: 88)
                                        .modifier(PlayerGlass(circle: true)).contentShape(Circle())
                                        .overlay {
                                            PlayerGestureSurface(onTap: { session.toggle(); touch() }, onDoubleTap: { _ in touch() }, onHold: { _ in }, onZoom: { _ in })
                                        }
                                        .accessibilityElement(children: .ignore)
                                        .accessibilityAddTraits(.isButton).accessibilityAction { session.toggle(); touch() }
                                        .accessibilityLabel(session.playing ? "Pause" : "Play").accessibilityIdentifier("player.playPause")
                                    transportButton("goforward.15", label: "Forward 15 seconds") { session.seek(session.position + 15); showFeedback("+15 seconds") }
                                }.transition(.opacity)
                            }
                            Spacer()
                            Group { timeline.padding(.horizontal, max(safeInsets.left, safeInsets.right) + 24).padding(.bottom, safeInsets.bottom + 20) }
                        }.background {
                            VStack { LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom).frame(height: 140); Spacer(); Group { LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom).frame(height: 180) } }.ignoresSafeArea().allowsHitTesting(false)
                        }.transition(.opacity)
                    }
                    if !controlsLocked, !session.opening, session.failure == nil {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                if let segment = session.skipSegments.first(where: { $0.contains(session.clock.displayPosition) }) {
                                    PlaybackEpisodeActionButton(title: segment.kind == .outro && session.nextCatalogRequest != nil ? "Delete & Next Episode" : "Skip " + (segment.kind == .outro ? "Credits" : segment.kind.rawValue.capitalized), segment: segment,
                                        position: { session.clock.displayPosition }, isPlaybackActive: { (native ? session.nativePlayer.timeControlStatus == .playing : session.player.isPlaying) && !session.buffering && !session.opening && !session.casting }) {
                                        if segment.kind == .outro, session.nextCatalogRequest != nil { openNextEpisode() }
                                        else { session.seek(segment.end); touch() }
                                    }.accessibilityIdentifier("player.skipSegment")
                                } else if session.nextCatalogRequest != nil, PlaybackCompletionPolicy.shouldOfferNextEpisode(position: session.clock.displayPosition, duration: session.duration) {
                                    PlaybackEpisodeActionButton(title: "Delete & Next Episode", action: openNextEpisode)
                                        .accessibilityIdentifier("player.nextEpisodePrompt")
                                }
                            }
                        }.padding(.leading, 28).padding(.trailing, 28).padding(.bottom, 136)
                            .modifier(PlayerPromptVisibility(visible: !actionVisibility.hidden))
                    }
                    if native, controlsVisible, !controlsLocked, !session.opening, session.failure == nil {
                        HStack {
                            Spacer()
                            Button(action: openPlaybackSettings) {
                                Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
                            }.buttonStyle(.plain).modifier(PlayerGlass(circle: true))
                                .contentShape(Circle())
                                .highPriorityGesture(TapGesture().onEnded(openPlaybackSettings))
                                .opacity(0.86).accessibilityLabel("Playback settings").accessibilityIdentifier("player.settings")
                                .padding(.trailing, max(geometry.safeAreaInsets.trailing, viewportInsets.right) + 14)
                        }.transition(.opacity)
                    }
                    if controlsLocked, controlsVisible {
                        VStack { HStack { Spacer(); Button { controlsLocked = false; controlsVisible = true; touch() } label: { Label("Unlock", systemImage: "lock.fill").padding(12).background(.ultraThinMaterial, in: Capsule()) }.accessibilityIdentifier("player.unlock") }; Spacer() }
                            .padding(.top, safeInsets.top + 12)
                            .padding(.leading, safeInsets.left + 16).padding(.trailing, safeInsets.right + 16)
                    }
                    if session.opening {
                        VStack(spacing: 10) {
                            ProgressView(session.opening ? "Opening media…" : "Buffering…").tint(.white)
                            if session.current.remoteURL == nil {
                                Text(session.transfer.summary).font(.caption.monospacedDigit())
                                if session.transfer.total > 0 {
                                    ProgressView(value: Double(session.transfer.downloaded), total: Double(session.transfer.total)).frame(width: 220).tint(.white)
                                }
                                Text(session.transfer.waitingReads > 0 ? "Waiting for requested file bytes" : "Preparing playback").font(.caption2).foregroundStyle(.secondary)
                            }
                        }.padding(20).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18)).allowsHitTesting(false)
                    }
                    if session.buffering && !session.opening {
                        VStack { HStack {
                            ProgressView().tint(.white)
                            Text(session.transfer.summary).font(.caption2.monospacedDigit())
                            Spacer()
                        }.padding(10).background(.ultraThinMaterial, in: Capsule()).padding(.horizontal, 20)
                        Spacer()
                        }.padding(.top, viewportInsets.top + 68).allowsHitTesting(false).modifier(PlayerOverlayEntrance())
                    }
                    if let feedback {
                        Text(feedback).font(.headline.monospacedDigit()).padding(.horizontal, 20).padding(.vertical, 12).background(.ultraThinMaterial, in: Capsule()).allowsHitTesting(false).modifier(PlayerOverlayEntrance())
                    }
                    PlayerVolumeGestureBridge(levels: gestureLevels).frame(width: 1, height: 1).opacity(0.01).allowsHitTesting(false).accessibilityHidden(true)
                    if gestureLevels.visible, let level = gestureLevels.level {
                        HStack {
                            if level == .volume { Spacer() }
                            PlayerLevelIndicator(level: level, value: gestureLevels.value)
                            if level == .brightness { Spacer() }
                        }
                            .padding(.leading, safeInsets.left + 24).padding(.trailing, safeInsets.right + 24)
                            .environment(\.layoutDirection, .leftToRight)
                            .allowsHitTesting(false).modifier(PlayerOverlayEntrance())
                    }
                    if speedIndicatorVisible {
                        VStack {
                            PlayerSpeedLockIndicator(progress: speedDragProgress, speed: speedIndicatorValue)
                            Spacer()
                        }.padding(.top, max(geometry.safeAreaInsets.top, viewportInsets.top) + 64)
                            .allowsHitTesting(false)
                            .modifier(PlayerOverlayEntrance())
                    }
                    if let failure = session.failure {
                        VStack(spacing: 18) { Image(systemName: "exclamationmark.triangle").font(.largeTitle); Text(failure).multilineTextAlignment(.center); Button("Choose another source") { dismiss() }.buttonStyle(.borderedProminent) }.padding(28).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22)).padding()
                    }
                }
                .animation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion), value: activeActionID)
                .animation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion), value: controlsVisible)
                .animation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion), value: controlsLocked)
                .animation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion), value: gestureLevels.visible)
                .animation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion), value: speedIndicatorVisible)
                .animation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion), value: feedback)
                .animation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion), value: session.buffering && !session.opening)
                .allowsHitTesting(controlsVisible || activeActionID != nil || session.failure != nil || session.opening)
                .zIndex(10)

            }
        }
        .ignoresSafeArea()
        // AVKit moves its controls between windows during PiP. Their visibility
        // must not resize the fullscreen SwiftUI host in the middle of that move.
        .foregroundStyle(.white).preferredColorScheme(.dark).statusBarHidden(native || !controlsVisible)
        .onAppear { session.beginPresentation(environment: environment) }
        .task(id: session.catalogRequest?.contentID) {
            guard let request = session.catalogRequest, let library = session.library else { return }
            if let next = session.nextCatalogRequest, !library.isWatched(next) { return }
            guard !OfflineConnectivity.shared.isOffline else { return }
            session.nextCatalogRequest = await nextUnwatchedPlaybackRequest(after: request, environment: environment, library: library)
        }
        .task(id: session.duration > 0 && !session.opening) {
            guard let request = session.catalogRequest, session.duration > 0, !session.opening, !OfflineConnectivity.shared.isOffline else { return }
            let segments = await environment.playbackSkipSegments(for: request, duration: session.duration)
            guard !Task.isCancelled else { return }
            session.skipSegments = segments
        }
        .onChange(of: activeActionID) { _, _ in actionVisibility.newAction() }
        .onChange(of: session.playbackEnded) { _, ended in
            if ended { onPlaybackEnded?() }
            if ended, session.nextCatalogRequest != nil, UserDefaults.standard.object(forKey: "player.autoNext") as? Bool ?? true { openNextEpisode() }
        }
        .fullScreenCover(item: $nextSourcesRequest, onDismiss: { dismiss() }) { request in
            if OfflineConnectivity.shared.isOffline, let item = TelegramDownloads.shared.available(for: request).first {
                TelegramPlayerView(media: item.media, store: session.store, catalogRequest: request, library: session.library,
                                   nextCatalogRequest: session.library.flatMap { TelegramDownloads.shared.nextAvailable(after: request, library: $0) })
            } else { NavigationStack { TitleSourcesView(request: request, nextRequest: nil).toolbar { ToolbarItem(placement: .topBarLeading) { Button("Back", systemImage: "chevron.left") { nextSourcesRequest = nil } } } } }
        }
        .task(id: gestureLevels.adjusting) {
            guard !gestureLevels.adjusting else { return }
            var delay = 0.8
            #if DEBUG
            if ProcessInfo.processInfo.environment["VELAGRAM_UI_PERSIST_TRANSIENT_HUD"] == "1" { delay = 4 }
            #endif
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { gestureLevels.visible = false }
        }
        .task(id: speedIndicatorDismissal) {
            guard speedIndicatorDismissal != nil else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { speedIndicatorVisible = false }
        }
        .task(id: interaction.uuidString + String(session.playing)) {
            guard !session.useNative, session.playing, !UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled, !seeking, !settings, !speedHolding { withAnimation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion)) { controlsVisible = false } }
        }
        .onChange(of: session.playing) { _, playing in if !playing && session.userPaused { controlsVisible = true }; touch() }
        .onChange(of: scenePhase) { _, phase in
            session.handleScenePhase(phase)
            if phase != .active { gestureLevels.restoreBrightness() }
            if phase == .active { captionStyle = .current(); session.refreshCaptionAppearance() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name(kMACaptionAppearanceSettingsChangedNotification as String))) { _ in captionStyle = .current(); session.refreshCaptionAppearance() }
        .onDisappear {
            gestureLevels.restoreBrightness()
            session.presentationDisappeared()
        }
        .sheet(isPresented: $settings, onDismiss: { controlsVisible = true; touch() }) { TelegramPlaybackSettings(session: session) }
        .sheet(isPresented: $subtitlePicker, onDismiss: touch) { TelegramPlaybackSettings(session: session, subtitlesOnly: true) }
        .alert("Playback", isPresented: Binding(get: { session.notice != nil }, set: { if !$0 { session.notice = nil } })) { Button("OK") { session.notice = nil } } message: { Text(session.notice ?? "") }
    }
    private func openPlaybackSettings() { settings = true; touch() }
    private func openNextEpisode() {
        guard !advancingEpisode, nextSourcesRequest == nil, let request = session.prepareForNextCatalogEpisode() else { return }
        advancingEpisode = true
        Task {
            await session.close()
            do {
                if let completed = session.catalogRequest { try await TelegramDownloads.shared.deleteEpisode(completed, store: session.store) }
                if let advanceScanner { advanceScanner(request); dismiss() }
                else { nextSourcesRequest = request }
            } catch { advancingEpisode = false; session.notice = error.localizedDescription }
        }
    }
    private var viewportInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.safeAreaInsets ?? .zero
    }
    private func videoFrame(in size: CGSize) -> CGSize {
        let video = session.useNative ? session.nativePlayer.currentItem?.presentationSize ?? .zero : session.videoDimensions
        guard !session.fitToFill, video.width > 0, video.height > 0 else { return size }
        let factor = min(size.width / video.width, size.height / video.height)
        return CGSize(width: video.width * factor, height: video.height * factor)
    }
    private func captionBottom(in size: CGSize) -> CGFloat {
        let video = session.useNative ? session.nativePlayer.currentItem?.presentationSize ?? .zero : session.videoDimensions
        guard video.width > 0, video.height > 0, !session.fitToFill else { return controlsVisible ? 135 : 40 }
        let height = min(size.height, size.width * video.height / video.width)
        return max((size.height - height) / 2 + 12, size.width > size.height && controlsVisible ? 110 : 28)
    }
    private var headerTitle: String { session.catalogRequest?.media.title ?? session.current.title }
    private var headerEpisode: String? {
        if let episode = session.catalogRequest?.episode { return String(format: "S%02dE%02d", episode.seasonNumber, episode.number) }
        return session.current.episode.map { String(format: "S%02dE%02d", $0.season, $0.episode) }
    }
    private var header: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: { Image(systemName: "chevron.down").font(.headline).frame(width: 44, height: 44).modifier(PlayerGlass(circle: true)) }.accessibilityLabel("Close player")
            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle).font(.headline).lineLimit(1)
                if let episode = headerEpisode { Text(episode).font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.7)) }
            }
            Spacer(minLength: 4)
            if session.catalogRequest == nil, session.next != nil {
                Button { if session.catalogRequest != nil { openNextEpisode() } else { Task { await session.playQueueNext() } }; touch() } label: {
                    Image(systemName: "forward.end.fill").frame(width: 44, height: 44).modifier(PlayerGlass(circle: true))
                }.accessibilityLabel("Delete & next episode").accessibilityIdentifier("player.nextEpisode")
            }
            GoogleCastRouteButton(onTap: touch).frame(width: 40, height: 40)
            PlayerAirPlayButton(video: session.useNative, onPresent: { touch(); Task { await session.prepareAirPlay() } }).frame(width: 40, height: 40)
            Button { settings = true; touch() } label: { Image(systemName: "ellipsis").font(.title3.weight(.semibold)).frame(width: 44, height: 44).modifier(PlayerGlass(circle: true)) }.accessibilityLabel("Playback settings").accessibilityIdentifier("player.settings")
        }.padding(.vertical, 10)
    }
    private var timeline: some View {
        VStack(alignment: .trailing, spacing: 14) {
            HStack(spacing: 20) {
                Menu {
                    Button("Off", systemImage: session.subtitleName == "Off" ? "checkmark" : "captions.bubble.slash") { session.selectSubtitle(nil) }
                    ForEach(session.textTracks) { track in
                        Button(track.name.isEmpty ? "Subtitle track" : track.name, systemImage: track.selected ? "checkmark" : "captions.bubble") { session.selectSubtitle(track.id) }
                    }
                    Divider()
                    Button("Find or import subtitles…", systemImage: "plus") { subtitlePicker = true }
                } label: { Image(systemName: "captions.bubble") }.accessibilityLabel("Choose subtitles").accessibilityIdentifier("player.subtitles")
                Button { session.fitToFill.toggle(); touch() } label: { Image(systemName: session.fitToFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") }.accessibilityLabel(session.fitToFill ? "Fit video" : "Fill screen")
                Button { session.startPictureInPicture(); touch() } label: { Image(systemName: "pip.enter") }.disabled(!session.canPictureInPicture).accessibilityLabel("Picture in Picture")
                Spacer(minLength: 0)
                Button { controlsLocked = true; controlsVisible = true; session.releaseTemporarySpeed(); touch() } label: { Image(systemName: "lock.open") }.accessibilityLabel("Lock controls")
                Menu {
                    ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { speed in Button(String(format: "%.2g×", speed)) { session.setRate(speed); touch() } }
                } label: { Text(String(format: "%.2g×", session.requestedRate)).font(.subheadline.bold()) }.accessibilityLabel("Playback speed")
            }.font(.title3).frame(height: 32)
                .overlay { PlayerVolumeSlider().frame(width: 120, height: 30).allowsHitTesting(true) }
                .padding(.horizontal, 18).padding(.vertical, 10).modifier(PlayerGlass())
            PlaybackTimelineRow(session: session, seeking: $seeking, seekPosition: $seekPosition, onInteraction: touch)

        }
    }
    private func transportButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button { action(); touch() } label: { Image(systemName: symbol).font(.system(size: 32, weight: .medium)).frame(width: 56, height: 56) }.modifier(PlayerGlass(circle: true)).accessibilityLabel(label)
    }
    private func touch() { interaction = UUID() }
    private var activeActionID: String? {
        if let segment = session.skipSegments.first(where: { $0.contains(session.clock.displayPosition) }) { return segment.id }
        return session.nextCatalogRequest != nil && PlaybackCompletionPolicy.shouldOfferNextEpisode(position: session.clock.displayPosition, duration: session.duration) ? "nextEpisode" : nil
    }
    private func toggleControls() { session.diagnostics?.event("overlay_toggle", ["visible": controlsVisible ? 1 : 0]); actionVisibility.manualTap(controlsWereVisible: controlsVisible); os_signpost(.event, log: PlayerInteractionTrace.log, name: "Overlay visibility requested"); withAnimation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion)) { controlsVisible.toggle() }; touch() }
    private func doubleTap(_ fraction: CGFloat) {
        guard !controlsLocked else { return }
        let interval = PlaybackGesturePreferences.skipInterval()
        if fraction < 0.32 { session.seek(session.position - interval); showFeedback("−\(Int(interval)) seconds") }
        else if fraction > 0.68 { session.seek(session.position + interval); showFeedback("+\(Int(interval)) seconds") }
        else { session.toggle(); showFeedback(session.playing ? "Play" : "Pause") }
        UIImpactFeedbackGenerator(style: .light).impactOccurred(); touch()
    }
    private func hold(_ active: Bool) {
        speedHolding = active && !controlsLocked
        if active, !controlsLocked {
            speedSwipeCommitted = false; speedDragProgress = 0
            session.beginTemporarySpeed()
            if session.temporaryRate {
                speedIndicatorDismissal = nil
                speedIndicatorValue = 2
                withAnimation(reduceMotion ? nil : .easeIn(duration: 0.15)) { speedIndicatorVisible = true }
            }
            if session.temporaryRate { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        } else {
            session.releaseTemporarySpeed()
            if !speedSwipeCommitted {
                withAnimation(reduceMotion ? nil : .snappy) { speedDragProgress = 0 }
                speedIndicatorValue = session.requestedRate >= 2 ? 2 : 1
                if speedIndicatorVisible { speedIndicatorDismissal = UUID() }
            }
        }
        touch()
    }
    private func adjustLevel(_ level: PlayerGestureLevel, _ delta: CGFloat, _ active: Bool) {
        guard !controlsLocked, !session.casting, !speedHolding else { gestureLevels.end(); return }
        if active { gestureLevels.adjust(level, delta: delta) } else { gestureLevels.end() }
        touch()
    }
    private func speedDrag(_ progress: CGFloat) {
        guard speedHolding, !speedSwipeCommitted, session.temporaryRate else { return }
        speedDragProgress = progress
    }
    private func speedSwipe() {
        guard speedHolding, !speedSwipeCommitted, session.temporaryRate else { return }
        speedSwipeCommitted = true
        session.toggleSpeedLock()
        speedDragProgress = 1
        speedIndicatorValue = session.requestedRate >= 2 ? 2 : 1
        speedIndicatorDismissal = UUID()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        touch()
    }
    private func showFeedback(_ text: String) {
        feedback = text
        Task { try? await Task.sleep(for: .seconds(0.8)); if feedback == text { feedback = nil } }
    }
}

/// Only meaningful transitions publish. Raw engine polling never invalidates the
/// overlay merely by assigning the same playing/opening/buffering flags again.
@MainActor @Observable final class PlayerUIState {
    var opening = true
    var playing = false
    var buffering = false
    var duration: Double = 0
    var ended = false
}

@MainActor @Observable final class PlayerPlaybackClock {
    @ObservationIgnored var position: Double = 0 {
        didSet { if Int(position) != Int(displayPosition) { displayPosition = position } }
    }
    private(set) var displayPosition: Double = 0
}

/// A rate acknowledgement is not a measurement. Only contiguous, steady media
/// clock windows count; discontinuities and transitions discard the whole window.
struct PlaybackSpeedMeter {
    private var anchor: (media: Double, uptime: Double)?
    private var previous: (media: Double, uptime: Double)?
    private var requested: Double?
    private var settleUntil: Double = 0
    mutating func reset() { anchor = nil; previous = nil; requested = nil; settleUntil = 0 }
    mutating func sample(mediaTime: Double, uptime: Double, requestedRate: Double, stable: Bool) -> Double? {
        guard stable, mediaTime.isFinite, uptime.isFinite, requestedRate.isFinite, requestedRate > 0 else { reset(); return nil }
        if requested != requestedRate {
            reset(); requested = requestedRate; settleUntil = uptime + 2
        }
        defer { previous = (mediaTime, uptime) }
        if let previous {
            let wall = uptime - previous.uptime, media = mediaTime - previous.media
            guard wall > 0, wall < 2.5, media >= -0.1, media <= wall * max(4, requestedRate * 2) + 0.5 else {
                anchor = nil; settleUntil = uptime + 2; return nil
            }
        }
        guard uptime >= settleUntil else { return nil }
        guard let start = anchor else { anchor = (mediaTime, uptime); return nil }
        guard uptime - start.uptime >= 6 else { return nil }
        anchor = (mediaTime, uptime)
        return (mediaTime - start.media) / (uptime - start.uptime)
    }
}

/// An interval tree prunes expired subtrees, including overlapping ASS cues.
/// Build once per track; each clock tick visits only matching intervals and their ancestors.
struct PlaybackCaptionIndex {
    private let cues: [SubtitleCue]
    private var maximumEnds: [Double]
    init(cues: [SubtitleCue]) {
        self.cues = cues.sorted { $0.startTime < $1.startTime }
        maximumEnds = Array(repeating: -.infinity, count: max(1, cues.count * 4))
        if !cues.isEmpty { build(node: 1, lower: 0, upper: cues.count) }
    }
    private mutating func build(node: Int, lower: Int, upper: Int) {
        if upper - lower == 1 { maximumEnds[node] = cues[lower].endTime; return }
        let middle = (lower + upper) / 2
        build(node: node * 2, lower: lower, upper: middle)
        build(node: node * 2 + 1, lower: middle, upper: upper)
        maximumEnds[node] = max(maximumEnds[node * 2], maximumEnds[node * 2 + 1])
    }
    func text(at time: Double) -> String {
        guard time.isFinite, !cues.isEmpty else { return "" }
        var matches: [String] = []
        collect(node: 1, lower: 0, upper: cues.count, time: time, matches: &matches)
        return matches.joined(separator: "\n")
    }
    private func collect(node: Int, lower: Int, upper: Int, time: Double, matches: inout [String]) {
        guard maximumEnds[node] > time, cues[lower].startTime <= time else { return }
        if upper - lower == 1 { matches.append(cues[lower].text); return }
        let middle = (lower + upper) / 2
        collect(node: node * 2, lower: lower, upper: middle, time: time, matches: &matches)
        collect(node: node * 2 + 1, lower: middle, upper: upper, time: time, matches: &matches)
    }
}

private struct PlaybackTimelineRow: View {
    let session: TelegramPlayerSession
    @Binding var seeking: Bool
    @Binding var seekPosition: Double
    let onInteraction: () -> Void
    var body: some View {
        let position = session.clock.displayPosition
        HStack(spacing: 12) {
            Text(CaptionTimeline.timestamp(seeking ? seekPosition : position)).frame(minWidth: 34)
            Slider(value: Binding(get: { seeking ? seekPosition : position }, set: { seekPosition = $0 }), in: 0...max(1, session.duration)) { editing in
                if editing { seekPosition = session.position }
                seeking = editing; onInteraction()
                if !editing { session.seek(seekPosition) }
            }.tint(.white).controlSize(.mini).disabled(session.duration <= 0)
                .accessibilityLabel("Playback position").accessibilityIdentifier("player.timeline")
                .accessibilityValue(CaptionTimeline.timestamp(seeking ? seekPosition : position))
            Text("−" + CaptionTimeline.timestamp(max(0, session.duration - position))).frame(minWidth: 40)
        }.font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 16).padding(.vertical, 8).modifier(PlayerGlass())
    }
}
