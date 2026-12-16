import SwiftUI
import Observation
import UIKit

/// Pausing retains each search's page/cursor and its results. In-flight
/// requests may finish, but the next request waits without occupying TDLib.
@MainActor @Observable final class ScannerPauseGate {
    var paused = false {
        didSet {
            guard !paused, oldValue != paused else { return }
            let pending = Array(waiters.values); waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    func wait() async throws {
        try Task.checkCancellation()
        guard paused else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if !paused { continuation.resume() }
                else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }
    func activeTimeout(_ seconds: Int) async throws {
        for _ in 0..<seconds { try await wait(); try await Task.sleep(for: .seconds(1)) }
        try await wait()
    }
}

@MainActor @Observable final class TitleSourcesModel {
    var web: [PlaybackCandidate] = []
    var telegram: [TelegramMedia] = [] { didSet { telegramRevision += 1 } }
    private(set) var telegramRevision = 0
    let pauseGate = ScannerPauseGate()
    var manuallyPaused = false
    var searching = true
    var scanProgress: TelegramScanProgress?
    var statuses: [String: String] = [:]
    var failure: String?
    var openingID: String?
    var sort: SourceResultSort = .quality
    var ascending = false
    var searchText = ""
    var sourceFilter = "All"
    var excludedText = ""
    var fileType = "All"
    var pages = 4
    var scanID = UUID()
    @ObservationIgnored private var infoCache: [String: (TelegramMedia, String, SourceResultInfo)] = [:]
    @ObservationIgnored private var groupedInput: [TelegramMedia] = []
    @ObservationIgnored private var groupedResults: [TelegramReleaseGroup] = []
    @ObservationIgnored private var dateCache: [String: (TelegramMedia, Int)] = [:]
    func sourceInfo(_ media: TelegramMedia, origin: String) -> SourceResultInfo {
        if let cached = infoCache[media.id], cached.0 == media, cached.1 == origin { return cached.2 }
        let metadata = infoCache[media.id].flatMap { $0.0 == media ? $0.2.metadata : nil } ?? TelegramCatalogMatching.metadata(media)
        let info = SourceResultInfo(id: media.id, title: media.name, origin: origin, metadata: metadata, date: media.date, additionalText: media.caption)
        infoCache[media.id] = (media, origin, info)
        return info
    }
    func groups(_ media: [TelegramMedia]) -> [TelegramReleaseGroup] {
        if groupedInput != media { groupedInput = media; groupedResults = TelegramReleaseGroup.group(media) }
        return groupedResults
    }
    func datePriority(_ media: TelegramMedia, request: PlaybackRequest) -> Int {
        let key = request.contentID + ":" + media.id
        if let cached = dateCache[key], cached.0 == media { return cached.1 }
        let value = TelegramCatalogMatching.dateDistance(media, context: PlaybackLookupContext(request: request)) ?? 2
        dateCache[key] = (media, value); return value
    }
    private func prepareResults(_ values: [TelegramMedia], store: TelegramStore, token: UUID) async {
        let fresh = values.filter { infoCache[$0.id]?.0 != $0 }
        let origins = Dictionary(values.map { ($0.chatID, store.chats[$0.chatID]?.title ?? "Telegram") }, uniquingKeysWith: { first, _ in first })
        let work = Task.detached(priority: .userInitiated) { () throws -> ([(TelegramMedia, String, SourceResultInfo)], [TelegramReleaseGroup]) in
            let prepared = try fresh.map { media in
                try Task.checkCancellation()
                let origin = origins[media.chatID] ?? "Telegram"
                let info = SourceResultInfo(id: media.id, title: media.name, origin: origin, metadata: TelegramCatalogMatching.metadata(media), date: media.date, additionalText: media.caption)
                return (media, origin, info)
            }
            try Task.checkCancellation()
            return (prepared, TelegramReleaseGroup.group(values))
        }
        do {
            let (prepared, groups) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            guard generation == token, !Task.isCancelled else { return }
            for (media, origin, info) in prepared { infoCache[media.id] = (media, origin, info) }
            groupedInput = values; groupedResults = groups
        } catch { /* A cancelled scan must not publish a stale batch. */ }
    }
    private var generation = UUID()
    private var lastProgress = Date.distantPast
    private var lastBatch = Date.distantPast
    private var pendingTelegram: [TelegramMedia] = []

    func scan(context: PlaybackLookupContext, providers: [any PlaybackProvider], store: TelegramStore, pages: Int, enrichedContext: Task<PlaybackLookupContext, Never>? = nil) async {
        do { try await pauseGate.wait() } catch { return }
        let token = UUID(); generation = token
        scanProgress = nil
        pendingTelegram = []; lastBatch = .distantPast; lastProgress = .distantPast
        web = []; telegram = []; statuses = [:]; failure = nil; searching = true
        defer { if generation == token { searching = false } }
        await withTaskGroup(of: Void.self) { group in
            for provider in providers + [VelagramStore.shared.iptvProvider()] + VelagramStore.shared.mediaServerProviders() {
                statuses[provider.id] = "Searching…"
                group.addTask { [weak self, gate = pauseGate] in
                    do {
                        func lookup(_ context: PlaybackLookupContext) async throws -> [PlaybackCandidate] {
                            try await withThrowingTaskGroup(of: [PlaybackCandidate].self) { timed in
                                timed.addTask { try await gate.wait(); return try await provider.candidates(for: context) }
                                timed.addTask { try await gate.activeTimeout(30); throw AppError.noStream }
                                defer { timed.cancelAll() }
                                return try await timed.next() ?? []
                            }
                        }
                        // Personal libraries can match IDs and original titles immediately.
                        // Don't hold them behind catalog translation or Telegram startup.
                        if (provider.id == "iptv" || provider.id.hasPrefix("server:")), enrichedContext != nil {
                            let immediate = try await lookup(context)
                            await self?.receive(immediate, provider: provider.id, token: token)
                            if provider.id.hasPrefix("server:"), !immediate.isEmpty { return }
                        }
                        let context = await enrichedContext?.value ?? context
                        try Task.checkCancellation()
                        let results = try await lookup(context)
                        await self?.receive(results, provider: provider.id, token: token)
                    } catch { await self?.status(provider.id, "Unavailable", token: token) }
                }
            }
            statuses["telegram"] = "Connecting to Telegram…"
            do {
                group.addTask { [weak self, transport = store.transport, gate = pauseGate] in
                    do {
                        await store.start()
                        for _ in 0..<40 {
                            let authorization = await store.authorization
                            let restoring = authorization == .null || authorization.type == "authorizationStateWaitTdlibParameters"
                            if !restoring { break }
                            try await Task.sleep(for: .milliseconds(100))
                        }
                        try Task.checkCancellation()
                        guard await store.ready else {
                            await self?.status("telegram", "Sign in to include Telegram", token: token)
                            return
                        }
                        let lookup = await enrichedContext?.value ?? context
                        try Task.checkCancellation()
                        await self?.status("telegram", "Searching your Telegram media…", token: token)
                        try await withThrowingTaskGroup(of: Void.self) { timed in
                            timed.addTask { [weak self] in
                                try await TelegramCatalogSearch(transport: transport).search(context: lookup, pages: pages, checkpoint: { try await gate.wait() }, onProgress: { [weak self] progress in
                                    await self?.receiveProgress(progress, token: token)
                                }) { [weak self] media in
                                    await self?.receiveTelegram(media, store: store, token: token)
                                }
                            }
                            timed.addTask { try await gate.activeTimeout(120); throw TelegramError(code: 408, message: "Search timed out. Available matches are shown; use Search deeper to continue.") }
                            defer { timed.cancelAll() }
                            _ = try await timed.next()
                        }
                        await self?.finishTelegram(store: store, token: token)
                    } catch { await self?.status("telegram", Task.isCancelled ? "Cancelled" : error.localizedDescription, token: token) }
                }
            }
            await group.waitForAll()
        }
    }
    private func receiveProgress(_ progress: TelegramScanProgress, token: UUID) {
        guard generation == token, !Task.isCancelled else { return }
        guard Date().timeIntervalSince(lastProgress) >= 0.3 || progress.completed == progress.total else { return }
        lastProgress = .now
        scanProgress = progress
    }
    private func receive(_ values: [PlaybackCandidate], provider: String, token: UUID) {
        guard generation == token, !Task.isCancelled else { return }
        var seen = Set(web.map(\.id)); web += values.filter { seen.insert($0.id).inserted }
        web.sort { $0.providerName.localizedStandardCompare($1.providerName) == .orderedAscending }
        let count = web.filter { $0.preference.providerID == provider }.count
        statuses[provider] = count == 0 ? "No matches" : "\(count) sources"
    }
    private func receiveTelegram(_ values: [TelegramMedia], store: TelegramStore, token: UUID) async {
        guard generation == token, !Task.isCancelled else { return }
        pendingTelegram = values
        guard Date().timeIntervalSince(lastBatch) >= 0.5 else { return }
        lastBatch = .now
        await prepareResults(values, store: store, token: token)
        guard generation == token, !Task.isCancelled else { return }
        telegram = values
        for id in Set(values.map(\.chatID)) where store.chats[id] == nil {
            guard generation == token, !Task.isCancelled else { return }
            do { try await pauseGate.wait() } catch { return }
            if let json = try? await store.transport.call("getChat", ["chat_id": .integer(id)], timeout: 5), let chat = TelegramChat(json) {
                store.chats[id] = chat
            }
        }
    }
    private func finishTelegram(store: TelegramStore, token: UUID) async {
        guard generation == token else { return }
        if telegram != pendingTelegram { await prepareResults(pendingTelegram, store: store, token: token) }
        guard generation == token, !Task.isCancelled else { return }
        if telegram != pendingTelegram { telegram = pendingTelegram }
        status("telegram", telegram.isEmpty ? "No matching files" : "\(TelegramReleaseGroup.group(telegram).count) releases · \(telegram.count) message locations", token: token) }
    private func status(_ provider: String, _ text: String, token: UUID) { if generation == token { statuses[provider] = text } }
    func open(_ candidate: PlaybackCandidate) async -> PlayableStream? {
        guard openingID == nil else { return nil }; openingID = candidate.id; failure = nil
        let token = generation
        defer { openingID = nil }
        do {
            let stream: PlayableStream
            if candidate.preference.providerID == "iptv" {
                stream = PlayableStream(candidate: candidate, source: try await candidate.resolve(), qualities: [])
            } else { stream = try await PlaybackDiscovery.prepare(candidate) }
            guard generation == token, !Task.isCancelled else { return nil }
            return stream
        }
        catch { if !Task.isCancelled { failure = "This source could not be opened. Choose another release or retry." } }
        return nil
    }
}

private struct AdvanceScannerKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (PlaybackRequest) -> Void)? = nil
}
extension EnvironmentValues {
    var advanceScanner: (@MainActor @Sendable (PlaybackRequest) -> Void)? {
        get { self[AdvanceScannerKey.self] }
        set { self[AdvanceScannerKey.self] = newValue }
    }
}

@MainActor final class ScannerPlaybackPresentation: Identifiable {
    enum Content { case telegram(TelegramPlayerSession), web(PlayableStream) }
    let id = UUID()
    let request: PlaybackRequest
    let nextRequest: PlaybackRequest?
    let content: Content
    init(request: PlaybackRequest, nextRequest: PlaybackRequest?, content: Content) {
        self.request = request; self.nextRequest = nextRequest; self.content = content
    }
    func stop() { if case .telegram(let session) = content { session.stop() } }
}

/// Owned by one scanner visit. Models and in-flight scans survive episode
/// switches, and are released/cancelled when the scanner leaves navigation.
@MainActor @Observable final class TitleSourcesSession {
    @ObservationIgnored private var models: [String: TitleSourcesModel] = [:]
    @ObservationIgnored private var scans: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var revisions: [String: String] = [:]
    private(set) var activeID: String?
    private(set) var playback: ScannerPlaybackPresentation?
    @ObservationIgnored private var playbackIntent = UUID()
    func presentTelegram(_ media: TelegramMedia, request: PlaybackRequest, nextRequest: PlaybackRequest?, store: TelegramStore, library: LibraryStore? = nil) {
        dismissPlayback()
        let session = TelegramPlayerSession(media: media, store: store, queue: [], catalogRequest: request, library: library)
        session.nextCatalogRequest = nextRequest
        playback = ScannerPlaybackPresentation(request: request, nextRequest: nextRequest, content: .telegram(session))
    }
    func open(_ candidate: PlaybackCandidate, request: PlaybackRequest, nextRequest: PlaybackRequest?, model: TitleSourcesModel) async {
        let intent = UUID(); playbackIntent = intent
        guard let stream = await model.open(candidate), playbackIntent == intent, playback == nil, activeID == request.contentID, !Task.isCancelled else { return }
        playback = ScannerPlaybackPresentation(request: request, nextRequest: nextRequest, content: .web(stream))
    }
    func dismissPlayback() {
        playbackIntent = UUID()
        playback?.stop()
        playback = nil
    }
    func activate(_ request: PlaybackRequest) {
        activeID = request.contentID
        for (id, model) in models {
            let paused = id != activeID || model.manuallyPaused
            if model.pauseGate.paused != paused { model.pauseGate.paused = paused }
        }
    }
    func togglePause(_ request: PlaybackRequest) {
        let model = model(for: request)
        model.manuallyPaused.toggle()
        model.pauseGate.paused = model.manuallyPaused || activeID != request.contentID
    }
    private var seasons: [Int: [MediaEpisode]] = [:]
    var episodes: [PlaybackRequest] = []
    func model(for request: PlaybackRequest) -> TitleSourcesModel {
        if let model = models[request.contentID] { return model }
        let model = TitleSourcesModel(); model.pauseGate.paused = request.contentID != activeID; models[request.contentID] = model; return model
    }
    func scan(request: PlaybackRequest, revision: String, operation: @escaping @MainActor () async -> Void) {
        let key = request.contentID
        guard revisions[key] != revision else { return }
        scans[key]?.cancel(); revisions[key] = revision
        let gate = model(for: request).pauseGate
        scans[key] = Task {
            do { try await gate.wait() } catch { return }
            await operation()
        }
    }
    func adjacent(to request: PlaybackRequest, offset: Int) -> PlaybackRequest? {
        let sequence = episodes.filter { ($0.episode?.seasonNumber == 0) == (request.episode?.seasonNumber == 0) }
        guard let index = sequence.firstIndex(where: { $0.contentID == request.contentID }), sequence.indices.contains(index + offset) else { return nil }
        return sequence[index + offset]
    }
    func seed(_ requests: [PlaybackRequest]) {
        var seen = Set(episodes.map(\.contentID))
        let additions = requests.filter { $0.episode != nil && seen.insert($0.contentID).inserted }
        guard !additions.isEmpty else { return }
        episodes = (episodes + additions).sorted { ($0.episode?.seasonNumber ?? 0, $0.episode?.number ?? 0) < ($1.episode?.seasonNumber ?? 0, $1.episode?.number ?? 0) }
    }
    func loadNeighbors(of request: PlaybackRequest, environment: AppEnvironment) async {
        guard request.media.kind == .series, let episode = request.episode else { return }
        do {
            let provider = try? await environment.registry.provider(id: request.media.providerID)
            let show: MediaItem
            if request.media.seasons.isEmpty {
                if let provider { show = try await provider.details(for: request.media) }
                else { show = try await environment.tmdbDetails(for: request.media) }
            } else { show = request.media }
            let ordered = show.seasons.filter { ($0.number == 0) == (episode.seasonNumber == 0) }.sorted { $0.number < $1.number }
            guard let index = ordered.firstIndex(where: { $0.number == episode.seasonNumber }) else { return }
            // Load the current season first; neighboring seasons only at a boundary.
            func load(_ season: MediaSeason) async throws -> [MediaEpisode] {
                if let values = seasons[season.number] { return values }
                let values: [MediaEpisode]
                if let provider { values = try await provider.episodes(for: season, show: show) }
                else { values = try await environment.tmdbEpisodes(for: season, show: show) }
                try Task.checkCancellation()
                seasons[season.number] = values
                seed(values.map { PlaybackRequest(media: show, episode: $0) })
                return values.sorted { $0.number < $1.number }
            }
            let values = try await load(ordered[index])
            if values.first?.number == episode.number, index > 0 { _ = try await load(ordered[index - 1]) }
            if values.last?.number == episode.number, ordered.indices.contains(index + 1) { _ = try await load(ordered[index + 1]) }
        } catch { /* Existing neighboring episodes remain usable when offline. */ }
    }
    deinit { for task in scans.values { task.cancel() } }
}

struct TitleSourcesView: View {
    @EnvironmentObject private var environment: AppEnvironment
    let request: PlaybackRequest
    let nextRequest: PlaybackRequest?
    var episodeRequests: [PlaybackRequest] = []
    @State private var current: PlaybackRequest?
    @State private var pendingPlaybackEpisode: PlaybackRequest?
    @State private var session: TitleSourcesSession
    init(request: PlaybackRequest, nextRequest: PlaybackRequest?, episodeRequests: [PlaybackRequest] = [], scannerSession: TitleSourcesSession? = nil) {
        self.request = request; self.nextRequest = nextRequest; self.episodeRequests = episodeRequests
        let session = scannerSession ?? TitleSourcesSession()
        _session = State(initialValue: session)
    }
    static func visibleEpisodeIDs(in requests: [PlaybackRequest], active: String) -> Set<String> {
        guard let index = requests.firstIndex(where: { $0.contentID == active }) else { return [active] }
        return Set(requests[max(0, index - 1)...min(requests.count - 1, index + 1)].map(\.contentID))
    }
    var body: some View {
        let active = current ?? request
        let pages = session.episodes.isEmpty ? [request] : session.episodes
        let model = session.model(for: active)
        let visibleIDs = Self.visibleEpisodeIDs(in: pages, active: active.contentID)
        TabView(selection: Binding(get: { active.contentID }, set: { id in
            if let target = pages.first(where: { $0.contentID == id }) { session.activate(target); current = target }
        })) {
            ForEach(pages, id: \.contentID) { page in
                ZStack {
                    Color.clear
                    if visibleIDs.contains(page.contentID) {
                        TitleSourcesContent(request: page, nextRequest: session.adjacent(to: page, offset: 1),
                                            previousRequest: session.adjacent(to: page, offset: -1), model: session.model(for: page), scannerSession: session)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .tag(page.contentID)
                .onAdvanceScanner { target in session.seed([target]); session.activate(target); current = target }
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .navigationTitle("Sources").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar { ScannerEpisodeToolbar(model: model, session: session, request: active) }
        .searchable(text: Binding(get: { model.searchText }, set: { model.searchText = $0 }), prompt: "Filter files, chats, quality…")
        .onAppear {
            session.seed(episodeRequests + [request, nextRequest].compactMap { $0 })
            session.activate(active)
        }
        .task(id: active.contentID) { await session.loadNeighbors(of: active, environment: environment) }
        // One stable presenter for the whole visit, outside the TabView's
        // disposable episode pages and their independently updating results.
        .fullScreenCover(item: Binding(get: { session.playback }, set: { if $0 == nil { session.dismissPlayback() } }), onDismiss: {
            if let target = pendingPlaybackEpisode {
                pendingPlaybackEpisode = nil
                session.seed([target]); session.activate(target); current = target
            }
        }) { presentation in
            Group {
                switch presentation.content {
                case .telegram(let player): TelegramPlayerView(session: player)
                case .web(let selected):
                    if selected.candidate.preference.providerID == "iptv" {
                        IPTVSourcePlayerView(stream: selected, request: presentation.request, library: environment.library, nextRequest: presentation.nextRequest)
                    } else {
                        PlayerScreen(request: presentation.request, nextRequest: presentation.nextRequest, initialStream: selected)
                    }
                }
            }
            .id(presentation.id)
            .environment(\.advanceScanner, { pendingPlaybackEpisode = $0 })
        }
    }
}

private struct ScannerEpisodeToolbar: ToolbarContent {
    @Bindable var model: TitleSourcesModel
    let session: TitleSourcesSession
    let request: PlaybackRequest
    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button { session.togglePause(request) } label: { Image(systemName: model.manuallyPaused ? "play.fill" : "pause.fill") }
                .disabled(!model.searching).accessibilityLabel(model.manuallyPaused ? "Resume scanner" : "Pause scanner").accessibilityIdentifier("scanner.pause")
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("Sort by", selection: $model.sort) { ForEach(SourceResultSort.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Order", selection: $model.ascending) { Text("Ascending").tag(true); Text("Descending").tag(false) }
            } label: { Image(systemName: "arrow.up.arrow.down") }.accessibilityLabel("Sort sources")
        }
        ToolbarItem(placement: .primaryAction) {
            Button { if model.manuallyPaused { session.togglePause(request) }; model.scanID = UUID() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Rescan sources")
        }
    }
}

private extension View {
    func onAdvanceScanner(_ action: @escaping @MainActor @Sendable (PlaybackRequest) -> Void) -> some View {
        environment(\.advanceScanner, action)
    }
}

/// The primary playback entry point: pick the title first, then choose a release.
private struct TitleSourcesContent: View {
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let request: PlaybackRequest
    let nextRequest: PlaybackRequest?
    @Environment(\.advanceScanner) private var advanceScanner
    var previousRequest: PlaybackRequest?
    @Bindable var model: TitleSourcesModel
    let scannerSession: TitleSourcesSession
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var signIn = false
    @State private var downloads = TelegramDownloads.shared
    @State private var connectivity = OfflineConnectivity.shared
    @State private var showDownloads = false
    @State private var deletionError: String?
    @State private var removal: TelegramMedia?
    private var filter: String { model.sourceFilter }
    private var searchText: String { model.searchText }
    private var excludedText: String { model.excludedText }
    private var fileType: String { model.fileType }
    private var sort: SourceResultSort { model.sort }
    private var ascending: Bool { model.ascending }
    private let store = TelegramStore.shared
    private var showWeb: Bool { filter != "Telegram" }
    private var showTelegram: Bool { filter == "All" || filter == "Telegram" }

    private func moveEpisode(_ episode: PlaybackRequest?) {
        guard let episode, model.openingID == nil else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { advanceScanner?(episode) }
    }

    private func info(_ item: TelegramMedia) -> SourceResultInfo {
        model.sourceInfo(item, origin: store.chats[item.chatID]?.title ?? "Telegram")
    }
    private func info(_ item: PlaybackCandidate) -> SourceResultInfo {
        SourceResultInfo(id: item.id, title: item.preference.serverName, origin: item.providerName, metadata: item.displayMetadata, date: nil)
    }
    private var fileTypes: [String] {
        let telegram = (downloads.knownTelegram(for: request, store: store) + model.telegram + downloads.available(for: request).map(\.media))
            .compactMap { info($0).metadata?.container }
        return Array(Set(telegram + model.web.compactMap { $0.displayMetadata?.container }).filter { !$0.isEmpty }).sorted()
    }
    private func localMatches(_ item: TelegramSavedDownload) -> Bool {
        info(item.media).matches(searchText, excluding: excludedText, fileType: fileType)
    }
    private var telegramResults: [TelegramReleaseGroup] {
        let local = downloads.available(for: request)
        let groups = model.groups(downloads.knownTelegram(for: request, store: store) + model.telegram)
        let metadata = Dictionary(groups.flatMap(\.locations).map { ($0.id, info($0)) }, uniquingKeysWith: { first, _ in first })
        return groups.compactMap { group in
            guard !group.locations.contains(where: { media in local.contains { OfflineLibraryIndex.sameRelease($0.media, media) } }) else { return nil }
            let locations = group.locations.filter { metadata[$0.id]?.matches(searchText, excluding: excludedText, fileType: fileType) == true }
            return locations.isEmpty ? nil : TelegramReleaseGroup(id: group.id, locations: locations)
        }
    }
    private var webResults: [PlaybackCandidate] {
        let localIDs = Set(downloads.available(for: request).compactMap(\.sourceID))
        return model.web.filter { candidate in
            guard info(candidate).matches(searchText, excluding: excludedText, fileType: fileType), !localIDs.contains(candidate.id) else { return false }
            switch filter {
            case "All": return true
            case "Servers": return candidate.preference.providerID.hasPrefix("server:")
            case "IPTV": return candidate.preference.providerID == "iptv"
            case "Web": return candidate.preference.providerID != "iptv" && !candidate.preference.providerID.hasPrefix("server:")
            default: return false
            }
        }
    }
    private enum Choice: Identifiable {
        case telegram(TelegramReleaseGroup), web(PlaybackCandidate)
        var id: String { switch self { case .telegram(let group): "telegram:" + group.id; case .web(let candidate): "web:" + candidate.id } }
    }
    private func info(_ choice: Choice) -> SourceResultInfo {
        switch choice { case .telegram(let group): info(group.representative); case .web(let candidate): info(candidate) }
    }
    private var choices: [Choice] {
        let last = library.sourceHistory(for: request).first
        return ((showTelegram ? telegramResults.map(Choice.telegram) : []) + (showWeb ? webResults.map(Choice.web) : []))
            .map { choice in
                let datePriority: Int
                if case .telegram(let group) = choice {
                    datePriority = model.datePriority(group.representative, request: request)
                } else { datePriority = 2 }
                return (choice, info(choice), datePriority)
            }
            .sorted {
                if ($0.0.id == last) != ($1.0.id == last) { return $0.0.id == last }
                if $0.2 != $1.2 { return $0.2 < $1.2 }
                return SourceResultInfo.ordered($0.1, $1.1, by: sort, ascending: ascending)
            }.map { $0.0 }
    }

    @ViewBuilder private func playedBadge(_ identity: String) -> some View {
        let history = library.sourceHistory(for: request)
        if history.contains(identity) {
            let last = history.first == identity
            Label(last ? "Last played · Pinned" : "Recently played", systemImage: last ? "pin.fill" : "clock.arrow.circlepath")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(last ? environment.theme.accentBright : .secondary)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(last ? environment.theme.accent.opacity(0.15) : Color.secondary.opacity(0.1), in: Capsule())
                .accessibilityIdentifier(last ? "source.lastPlayed" : "source.recentlyPlayed")
        }
    }

    @ViewBuilder private func cacheStatus(_ group: TelegramReleaseGroup, active: Bool) -> some View {
        let files = group.locations.compactMap { $0.fileID.flatMap { downloads.partialFiles[$0] ?? store.files[$0] } }
        if let file = files.filter({ !$0.localPath.isEmpty && FileManager.default.fileExists(atPath: $0.localPath) }).max(by: { $0.downloadedSize < $1.downloadedSize }), file.downloadedSize > 0, !file.completed, !active {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Partially cached", systemImage: "internaldrive")
                    Spacer()
                    if file.size > 0 {
                        Text(DownloadTransferProgress(received: file.downloadedSize, total: file.size, bytesPerSecond: 0, sampledAt: 0).percentage)
                    }
                }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
                if !active {
                    if file.size > 0 {
                        ProgressView(value: Double(min(file.downloadedSize, file.size)), total: Double(file.size))
                            .tint(environment.theme.accent.opacity(0.7))
                    }
                    Text(ByteCountFormatter.string(fromByteCount: file.downloadedSize, countStyle: .file) + " on device · Internet needed for the rest")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }.accessibilityElement(children: .combine)
        }
    }

    private func localIdentity(_ item: TelegramSavedDownload) -> String {
        item.sourceID.map { "web:" + $0 } ?? "telegram:" + (TelegramReleaseGroup.group([item.media]).first?.id ?? item.media.id)
    }

    private var pinnedLocal: TelegramSavedDownload? {
        guard let last = library.sourceHistory(for: request).first else { return nil }
        return downloads.available(for: request).first { localIdentity($0) == last && localMatches($0) }
    }
    private var pinnedChoice: Choice? {
        guard pinnedLocal == nil, let last = library.sourceHistory(for: request).first else { return nil }
        return choices.first { $0.id == last }
    }

    private var otherLocalSources: [TelegramSavedDownload] {
        downloads.available(for: request).filter { $0.id != pinnedLocal?.id && localMatches($0) }.sorted { $0.savedAt > $1.savedAt }
    }
    @ViewBuilder private func choiceRow(_ choice: Choice) -> some View {
        switch choice {
        case .telegram(let group): telegramRow(group)
        case .web(let candidate): webRow(candidate)
        }
    }

    private func deleteButton(_ media: TelegramMedia) -> some View {
        Button(role: .destructive) {
            removal = media
        } label: { Image(systemName: "trash").frame(minWidth: 44, minHeight: 44) }
        .accessibilityLabel("Delete downloaded source")
    }
    private func localRow(_ item: TelegramSavedDownload) -> some View {
        let transfer = downloads.active.values.first { OfflineLibraryIndex.sameRelease($0, item.media) }?.fileID.map { "telegram:\($0)" }
        return VStack(alignment: .leading, spacing: 10) {
            playedBadge(localIdentity(item))
            if let format = SourceFileFormat.name(title: item.media.name, container: info(item.media).metadata?.container) {
                SourceFileFormatBadge(format: format)
            }
            HStack {
                Button { scannerSession.presentTelegram(item.media, request: request, nextRequest: nextRequest, store: store, library: environment.library) } label: {
                    Label(item.isCached ? "Cached · \(item.media.name)" : "Downloaded · \(item.media.name)", systemImage: item.isCached ? "internaldrive" : "checkmark.circle.fill")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                deleteButton(item.media)
                if item.isCached, transfer == nil {
                    Button { downloads.begin(item.media, store: store) } label: { Image(systemName: "arrow.down.circle") }.accessibilityLabel("Keep download")
                }
            }
            if let transfer {
                if let progress = downloads.transferProgress[transfer] { DownloadTransferProgressView(progress: progress) }
                ConfirmCancelDownloadButton { downloads.cancelTransfer(transfer, store: store) }
            }
        }
    }
    private func telegramRow(_ group: TelegramReleaseGroup) -> some View {
        let item = group.representative
        let fileID = group.locations.compactMap(\.fileID).first { downloads.active[$0] != nil } ?? item.fileID
        let active = fileID.map { downloads.active[$0] != nil } ?? false
        let saved = downloads.saved.contains { !$0.isCached && OfflineLibraryIndex.sameRelease($0.media, item) }
        return VStack(alignment: .leading, spacing: 12) {
            playedBadge("telegram:" + group.id)
            HStack(alignment: .top, spacing: 12) {
                Button { scannerSession.presentTelegram(item, request: request, nextRequest: nextRequest, store: store, library: environment.library) } label: {
                    SourceReleaseRow(title: item.name, provider: "Telegram", metadata: info(item).metadata, chatName: store.chats[item.chatID]?.title ?? (model.searching ? "Loading chat…" : "Chat unavailable"), messageDate: item.date)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityHint("Play this release")
                .accessibilityIdentifier("source.telegram.\(item.id)")
                if group.locations.contains(where: { media in media.fileID.flatMap { store.files[$0] }?.downloadedSize ?? 0 > 0 }) { deleteButton(item) }
                if let id = fileID {
                    SourceDownloadButton(active: active, saved: saved, progress: downloads.transferProgress["telegram:\(id)"]) {
                        if active { downloads.cancel(id, store: store) }
                        else if !saved { downloads.track(item, request: request, store: store); downloads.begin(item, store: store) }
                    }
                }
            }
            if request.episode != nil, item.episode == nil, let distance = TelegramCatalogMatching.dateDistance(item, context: PlaybackLookupContext(request: request)), distance <= 1 {
                Text(distance == 0 ? "Air date match" : "Date match · ±1 day")
                    .font(.caption).foregroundStyle(.secondary)
            }
            cacheStatus(group, active: active)
            if active, let id = fileID, let progress = downloads.transferProgress["telegram:\(id)"] {
                DownloadTransferProgressView(progress: progress)
            }
            if let id = fileID, let error = downloads.errors[id] { Text(error).font(.caption).foregroundStyle(.orange) }
            if group.locations.count > 1 {
                Text("\(group.locations.count) available copies").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
    }
    private func webRow(_ candidate: PlaybackCandidate) -> some View {
        let active = downloads.webActive.contains(candidate.id)
        let saved = downloads.available(for: request).contains { $0.sourceID == candidate.id }
        let progress = downloads.transferProgress["web:" + candidate.id]
        return VStack(alignment: .leading, spacing: 12) {
            playedBadge("web:" + candidate.id)
            HStack(alignment: .top, spacing: 12) {
                Button { Task { await scannerSession.open(candidate, request: request, nextRequest: nextRequest, model: model) } } label: {
                    HStack {
                        SourceReleaseRow(title: candidate.preference.serverName, provider: candidate.providerName, metadata: candidate.displayMetadata, sourceIdentity: candidate.sourceIdentity)
                        if model.openingID == candidate.id { ProgressView() }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(model.openingID != nil)
                SourceDownloadButton(active: active, saved: saved, progress: progress) {
                    if active { downloads.cancelWeb(candidate.id) }
                    else if !saved { downloads.begin(candidate, request: request) }
                }
            }
            if active, let progress { DownloadTransferProgressView(progress: progress) }
            if let error = downloads.webErrors[candidate.id] { Text(error).font(.caption).foregroundStyle(.orange) }
        }.padding(16)
    }
    var body: some View {
        let allChoices = choices
        let last = library.sourceHistory(for: request).first
        let pinnedChoice = allChoices.first { $0.id == last }
        let otherChoices = allChoices.filter { $0.id != pinnedChoice?.id }
        let otherLocalSources = self.otherLocalSources
        return Group {
            List {
                Section {
                    Text(request.displayTitle).font(.title2.bold())
                    Text("Choose a source to play").foregroundStyle(.secondary)
                    if let episode = request.episode {
                        HStack {
                            Button { moveEpisode(previousRequest) } label: { Image(systemName: "chevron.backward").frame(width: 44, height: 44).background(.thinMaterial, in: Circle()) }
                                .disabled(previousRequest == nil).accessibilityLabel("Previous episode").accessibilityIdentifier("scanner.previousEpisode")
                            Spacer()
                            Text(String(format: "S%02d · E%02d", episode.seasonNumber, episode.number)).font(.subheadline.monospacedDigit().weight(.semibold))
                            Spacer()
                            Button { moveEpisode(nextRequest) } label: { Image(systemName: "chevron.forward").frame(width: 44, height: 44).background(.thinMaterial, in: Circle()) }
                                .disabled(nextRequest == nil).accessibilityLabel("Next episode").accessibilityIdentifier("scanner.nextEpisode")
                        }.buttonStyle(.borderless)
                    }
                    Picker("Sources", selection: $model.sourceFilter) {
                        ForEach(["All", "Telegram", "Web", "IPTV", "Servers"], id: \.self) { Text($0).tag($0) }
                    }.pickerStyle(.segmented)
                    SourceFiltersView(excluding: $model.excludedText, fileType: $model.fileType, fileTypes: fileTypes)
                    IPTVLoadingStatus()
                    ScannerProgressDetails(model: model)
                    if let failure = model.failure { Text(failure).foregroundStyle(.orange) }
                }
                if let pinnedLocal {
                    Section("Last played") { localRow(pinnedLocal) }
                } else if let pinnedChoice {
                    Section("Last played") {
                        choiceRow(pinnedChoice)
                            .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
                            .listRowBackground(Color.clear)
                            .background(VelagramTheme.surface, in: RoundedRectangle(cornerRadius: 20))
                            .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(environment.theme.accent.opacity(0.35)) }
                    }
                }
                if !otherLocalSources.isEmpty {
                    Section("On this device · instant playback") {
                        ForEach(otherLocalSources) { item in localRow(item) }
                    }
                }
                Section("\(pinnedChoice == nil ? (filter == "All" ? "Sources" : filter) : "More sources") · \(otherChoices.count)") {
                    if showTelegram, !store.ready {
                        Button("Connect Telegram") { signIn = true }
                        Text("Sign in once to find matching files across your Telegram chats automatically.").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(otherChoices) { choice in
                        choiceRow(choice)
                    }
                    .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .background(VelagramTheme.surface, in: RoundedRectangle(cornerRadius: 20))
                    .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(VelagramTheme.border) }
                    if allChoices.isEmpty, !model.searching { Text(searchText.isEmpty && excludedText.isEmpty && fileType == "All" ? (downloads.available(for: request).isEmpty ? "No matching sources found." : "No additional streaming sources found.") : "No results match this filter.").foregroundStyle(.secondary) }
                    if showTelegram { ScannerTelegramStatus(model: model) }
                }
                Section {
                    Button("Search deeper in Telegram") { model.pages += 2; model.scanID = UUID() }.disabled(model.searching || !store.ready)
                    ScannerProviderStatuses(model: model)
                    Text("Quality and format are reported by the source or inferred from the release name. Availability is checked when you select it.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background { environment.theme.backgroundGradient.ignoresSafeArea() }
            .tint(environment.theme.accent)
            .environment(\.defaultMinListRowHeight, 44)
            .accessibilityScrollAction { direction in
                if direction == .trailing { moveEpisode(layoutDirection == .leftToRight ? nextRequest : previousRequest) }
                if direction == .leading { moveEpisode(layoutDirection == .leftToRight ? previousRequest : nextRequest) }
            }
        }
        .onChange(of: VelagramStore.shared.hiddenCategories) { _, _ in model.scanID = UUID() }
        .onChange(of: VelagramStore.shared.busy) { _, busy in
            if !busy { model.scanID = UUID() }
        }
        .onChange(of: connectivity.isOffline) { _, offline in if offline { showDownloads = true } }
        .task(id: model.telegramRevision) {
            for item in model.telegram {
                guard !Task.isCancelled else { return }
                guard let id = item.fileID else { continue }
                if store.files[id] == nil,
                   let response = try? await store.transport.call("getFile", ["file_id": .integer(Int64(id))], timeout: 5),
                   let file = TelegramFile(response) { store.files[id] = file }
            }
            guard !Task.isCancelled else { return }
            downloads.trackCachedSources(model.telegram, request: request, store: store)
        }
        .confirmationDialog("Remove downloaded source?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), titleVisibility: .visible) {
            Button("Remove download", role: .destructive) {
                if let media = removal {
                    Task { do { try await downloads.deleteSource(media, store: store) } catch { deletionError = error.localizedDescription } }
                }
                removal = nil
            }
            Button("Cancel", role: .cancel) { removal = nil }
        } message: { Text("Watch history and other sources are kept.") }
        .task(id: String(store.ready) + String(scannerSession.activeID == request.contentID)) {
            guard scannerSession.activeID == request.contentID else { return }
            await downloads.refreshKnownFiles(for: request, store: store)
        }
        .alert("Could not delete source", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) { Button("OK") { deletionError = nil } } message: { Text(deletionError ?? "") }
        .navigationDestination(isPresented: $showDownloads) { DownloadsView() }
        .task(id: model.scanID.uuidString + String(connectivity.isOffline)) {
            downloads.reload()
            guard !connectivity.isOffline else { model.searching = false; showDownloads = true; return }
            scannerSession.scan(request: request, revision: model.scanID.uuidString + String(connectivity.isOffline)) { [model, environment, store, request] in
                let enrichment = Task { await environment.playbackContext(for: request) }
                defer { enrichment.cancel() }
                await model.scan(context: PlaybackLookupContext(request: request),
                                 providers: await environment.registry.playbackProviders(),
                                 store: store, pages: model.pages, enrichedContext: enrichment)
            }
        }
        .sheet(isPresented: $signIn, onDismiss: { model.scanID = UUID() }) {
            NavigationStack { TelegramRootView().toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { signIn = false } } } }
        }
    }
}

private struct ScannerProgressDetails: View {
    let model: TitleSourcesModel
    @AppStorage("telegram.scan.showProgress") private var expanded = true
    var body: some View {
        if model.searching {
            HStack(spacing: 10) {
                if !model.pauseGate.paused { ProgressView() }
                Text(model.pauseGate.paused ? "Scan paused" : "Scanning sources…").foregroundStyle(.secondary)
                Spacer()
            }
        }
        DisclosureGroup("Search details", isExpanded: $expanded) {
            if let progress = model.scanProgress {
                ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total)))
                Text("\(progress.completed)/\(progress.total) search options").font(.caption.monospacedDigit())
                Text(progress.task).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            } else if model.searching { Text("Loading title translations and preparing providers…").font(.caption).foregroundStyle(.secondary) }
        }
    }
}
private struct ScannerTelegramStatus: View {
    let model: TitleSourcesModel
    var body: some View { Text(model.statuses["telegram"] ?? "Preparing Telegram…").font(.caption).foregroundStyle(.secondary) }
}
private struct ScannerProviderStatuses: View {
    let model: TitleSourcesModel
    var body: some View {
        DisclosureGroup("Provider status") {
            ForEach(model.statuses.keys.sorted(), id: \.self) { id in
                HStack { Text(id == "telegram" ? "Telegram" : id); Spacer(); Text(model.statuses[id] ?? "").foregroundStyle(.secondary) }.font(.caption)
            }
        }
    }
}

private struct SourceReleaseRow: View {
    let title: String
    let provider: String
    let metadata: StreamDisplayMetadata?
    var sourceIdentity: SourceIdentity = .telegram
    var chatName: String? = nil
    var messageDate: Date? = nil
    private var details: String {
        var values = provider == sourceIdentity.name ? [] : [provider]
        if let metadata {
            values += [metadata.quality, metadata.releaseType].compactMap { $0 }.filter { !$0.isEmpty }
            if let size = metadata.sizeBytes { values.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        }
        return values.joined(separator: " · ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(3)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SourceBadge(identity: sourceIdentity)
                if let format = SourceFileFormat.name(title: title, container: metadata?.container) {
                    SourceFileFormatBadge(format: format)
                }
                if !details.isEmpty { Text(details).font(.caption).foregroundStyle(Color.secondary) }
            }
            if let chatName { HStack(spacing: 6) { Image(systemName: "bubble.left.and.bubble.right"); Text(chatName) }.font(.caption).foregroundStyle(Color.secondary).lineLimit(2) }
            if let messageDate { HStack(spacing: 6) { Image(systemName: "calendar"); Text(messageDate.formatted(date: .abbreviated, time: .shortened)) }.font(.caption).foregroundStyle(Color.secondary) }
        }.padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// Shared badge for scanner rows and future source-selection surfaces.
struct SourceBadge: View {
    let identity: SourceIdentity
    private var tint: Color {
        switch identity.tint {
        case .cyan: .cyan
        case .purple: .purple
        case .orange: .orange
        case .green: .green
        case .teal: .teal
        }
    }
    var body: some View {
        HStack(spacing: 5) { Image(systemName: identity.systemImage); Text(identity.name) }
            .font(.caption.weight(.semibold)).foregroundStyle(tint)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(tint.opacity(0.3), lineWidth: 0.5) }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Source: " + identity.name)
            .accessibilityIdentifier("source.badge." + identity.id)
    }
}

/// A full-size tap target with a determinate transfer ring and cancel action.
private struct SourceDownloadButton: View {
    @EnvironmentObject private var environment: AppEnvironment
    let active: Bool
    let saved: Bool
    let progress: DownloadTransferProgress?
    let action: () -> Void
    @State private var confirmingCancellation = false

    var body: some View {
        Button { if active { confirmingCancellation = true } else { action() } } label: {
            ZStack {
                if active {
                    Circle().stroke(environment.theme.accent.opacity(0.2), lineWidth: 2.5)
                    if let fraction = progress?.fraction {
                        Circle().trim(from: 0, to: fraction)
                            .stroke(.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    if progress?.fraction != nil {
                        Image(systemName: "stop.fill").font(.system(size: 10, weight: .semibold))
                    }
                } else {
                    Image(systemName: saved ? "checkmark.circle.fill" : "arrow.down.to.line")
                        .font(.system(size: 22, weight: .medium))
                }
            }
            .frame(width: 28, height: 28)
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .alert("Cancel this download?", isPresented: $confirmingCancellation) {
            Button("Cancel download", role: .destructive, action: action)
            Button("Keep downloading", role: .cancel) {}
        }
        .disabled(saved && !active)
        .accessibilityLabel(active ? "Cancel download" : saved ? "Downloaded" : "Download")
        .accessibilityValue(active ? (progress?.fraction == nil ? "Preparing" : progress?.percentage ?? "") : "")
    }
}

/// Shared by provider libraries as well as the catalog source picker.
struct RemoteSourceDownloadControl: View {
    let candidate: PlaybackCandidate
    var request: PlaybackRequest? = nil
    var artworkURL: URL? = nil
    @State private var downloads = TelegramDownloads.shared

    private var downloadRequest: PlaybackRequest {
        request ?? PlaybackRequest(media: MediaItem(id: candidate.id, providerID: "offline",
            kind: .movie, title: candidate.preference.serverName, posterURL: artworkURL), episode: nil)
    }

    var body: some View {
        let active = downloads.webActive.contains(candidate.id)
        let saved = downloads.saved.contains {
            $0.sourceID == candidate.id && FileManager.default.fileExists(atPath: $0.url.path)
        }
        let progress = downloads.transferProgress["web:" + candidate.id]
        VStack(alignment: .leading, spacing: 4) {
            SourceDownloadButton(active: active, saved: saved, progress: progress) {
                if active { downloads.cancelWeb(candidate.id) }
                else { downloads.begin(candidate, request: downloadRequest) }
            }
            if active, let progress { Text(progress.percentage).font(.caption).monospacedDigit() }
            if let error = downloads.webErrors[candidate.id] {
                Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}


enum SourceFileFormat {
    static func name(title: String, container: String?) -> String? {
        let known = ["mp4", "mkv", "avi", "mov", "m4v", "webm", "ts", "m2ts", "m3u8", "wmv", "flv", "mpg", "mpeg", "vob", "ogg", "ogv", "3gp"]
        let ext = (title as NSString).pathExtension.lowercased()
        if known.contains(ext) { return ext.uppercased() }
        guard let raw = container?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), !raw.isEmpty else { return nil }
        return ["X-MATROSKA": "MKV", "MATROSKA": "MKV", "QUICKTIME": "MOV", "X-MSVIDEO": "AVI", "MPEGURL": "M3U8", "VND.APPLE.MPEGURL": "M3U8", "MP2T": "TS" ][raw] ?? raw
    }
    // Stable across launches and devices; Swift's randomized hashValue is unsuitable.
    static func hue(_ format: String) -> Double {
        switch format.uppercased() {
        case "MP4": return 0.56
        case "MKV": return 0.76
        case "AVI": return 0.09
        case "MOV": return 0.38
        case "M4V": return 0.91
        case "WEBM": return 0.46
        case "TS": return 0.15
        case "M2TS": return 0.20
        case "M3U8": return 0.64
        default:
            let hash = format.uppercased().utf8.reduce(UInt64(2166136261)) { ($0 ^ UInt64($1)) &* 16777619 }
            return Double(hash % 360) / 360
        }
    }
}
struct SourceFileFormatBadge: View {
    let format: String
    private var tint: Color { Color(hue: SourceFileFormat.hue(format), saturation: 0.62, brightness: 0.95) }
    var body: some View {
        Text(format).font(.caption2.weight(.bold)).foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(tint.opacity(0.3), lineWidth: 0.5) }
            .fixedSize().accessibilityLabel("File type " + format)
    }
}

#if DEBUG
struct ScannerEpisodeFixtureHost: View {
    @State private var session: TitleSourcesSession
    private let requests: [PlaybackRequest]
    init() {
        let session = TitleSourcesSession()
        let show = MediaItem(id: "scanner-fixture", providerID: "scanner-fixture", kind: .series, title: "Scanner Fixture")
        let requests = (1...3).map { number in
            PlaybackRequest(media: show, episode: MediaEpisode(id: "fixture-\(number)", providerID: "scanner-fixture", showID: show.id, seasonNumber: 1, number: number, title: "Episode \(number)", overview: nil, posterURL: nil))
        }
        session.seed(requests)
        for (index, request) in requests.enumerated() {
            let model = session.model(for: request)
            model.searching = true; model.statuses["telegram"] = "Cached scanner results"
            model.telegram = [TelegramMedia(chatID: 0, messageID: Int64(index + 1), fileID: nil, name: "Scanner.Fixture.S01E0\(index + 1).mkv", caption: "", date: .now, size: 1_000_000, duration: 100, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)]
            session.scan(request: request, revision: model.scanID.uuidString + "false") {}
        }
        _session = State(initialValue: session); self.requests = requests
    }
    var body: some View {
        NavigationStack { TitleSourcesView(request: requests[1], nextRequest: requests[2], episodeRequests: requests, scannerSession: session) }
    }
}
#endif
