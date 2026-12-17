import AVFoundation
import Foundation
import Network
import UIKit
import Testing
import VLCKit
@testable import Velagram

private final class TelegramFixtureBundle: NSObject {}

struct TelegramPlaybackTests {
    @MainActor @Test(arguments: ["streaming", "partial", "downloaded"])
    func nativeMP4SubtitlesThroughTelegramRangeBridge(mode: String) async throws {
        let fileURL = try #require(Bundle(for: TelegramFixtureBundle.self)
            .url(forResource: "TelegramNativePlayback", withExtension: "mp4"))
        let size = Int64(try #require(fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        let fileID = mode == "streaming" ? 991 : mode == "partial" ? 992 : 993
        let transport = NativeMP4FixtureTransport(url: fileURL, size: size, fileID: fileID, mode: mode)
        let media = TelegramMedia(chatID: 77, messageID: 88, fileID: fileID, name: "fixture.mp4",
            caption: "", date: .now, size: size, duration: 4, mimeType: "video/mp4",
            thumbnailFileID: nil, kind: .video, remoteURL: nil)
        let server = try TelegramStreamServer(transport: transport, media: media,
                                              localFile: mode == "downloaded" ? fileURL : nil)
        defer { server.stop() }
        _ = try await server.start(filename: media.name)
        let playlist = try await server.publishFragmentedMP4()
        if mode != "downloaded" { #expect(await transport.downloads > 0) }
        let subtitle = SubtitleSource(label: "Test external", languageCode: "en", url: URL(fileURLWithPath: "/fixture.srt"))
        let rendition = HLSSubtitleRendition(subtitle: subtitle, cues: [
            SubtitleCue(startTime: 0.1, endTime: 3.9, text: "Native external caption")
        ])
        let injected = try await HLSSubtitleInjector.prepare(
            source: PlaybackSource(url: playlist, headers: [:], subtitles: [], preferredPeakBitRate: nil),
            renditions: [rendition], client: HTTPClient()
        )
        let subtitleServer = HLSSubtitleLoopbackServer()
        let item = AVPlayerItem(url: try await subtitleServer.publish(injected))
        let player = AVPlayer(playerItem: item)
        let loadedGroup = try await item.asset.loadMediaSelectionGroup(for: .legible)
        let group = try #require(loadedGroup)
        let option = try #require(group.options.first { injected.displayNames.contains($0.displayName) })
        item.select(option, in: group)
        player.play()
        for _ in 0..<100 {
            if item.status == .failed || player.currentTime().seconds > 0.3 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(item.status == .readyToPlay, "AVPlayer error: \(String(describing: item.error))")
        #expect(player.currentTime().seconds > 0.3)
        #expect(item.currentMediaSelection.selectedMediaOption(in: group) == option)
        item.select(nil, in: group)
        #expect(item.currentMediaSelection.selectedMediaOption(in: group) == nil)
        let sought = await withCheckedContinuation { continuation in
            player.seek(to: CMTime(seconds: 2.5, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero) { continuation.resume(returning: $0) }
        }
        #expect(sought)
        player.pause()
    }

    @MainActor @Test func matroskaStreamsThroughTDLibRangeBridgeWithAudioAndSubtitles() async throws {
        await VLCSessionLifetime.waitUntilRetired()
        let url = try #require(Bundle(for: TelegramFixtureBundle.self).url(forResource: "TelegramPlayback", withExtension: "mkv"))
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let file = TelegramJSON.request("file", ["id": .integer(1), "size": .integer(Int64(size)), "local": .object([
            "path": .string(url.path), "is_downloading_completed": .bool(true), "downloaded_size": .integer(Int64(size))])])
        let transport = TelegramFixtureTransport { query in
            query.type == "getFile" ? file : .request("fileDownloadedPrefixSize", ["size": .integer(Int64(size))])
        }
        let media = TelegramMedia(chatID: 1, messageID: 1, fileID: 1, name: "TelegramPlayback.mkv", caption: "", date: .now,
            size: Int64(size), duration: 4, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)
        let server = try TelegramStreamServer(transport: transport, media: media)
        defer { server.stop() }
        let stream = try await server.start(filename: media.name)
        let session = TelegramPlayerSession(media: media, store: TelegramStore(transport: transport), queue: [])
        session.duration = 4
        let player = session.player
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        player.drawable = surface
        player.media = VLCMedia(url: stream)
        player.play()
        defer { session.stop() }
        var advanced = false
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(100))
            if player.state == .error { break }
            if player.time.intValue >= 500 { advanced = true; break }
        }
        #expect(advanced, "The real VideoLAN player must advance while reading the Telegram byte-range endpoint.")
        #expect(!player.audioTracks.isEmpty)
        #expect(!player.textTracks.isEmpty)
        session.seek(2)
        var sought = false
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            if player.time.intValue >= 1500 { sought = true; break }
        }
        #expect(sought, "Seeking must reach the requested portion of the Telegram media, not restart near zero.")
        await session.close()
    }
}

// VLC/iOS may close the request's write half while still reading its response.
// An inbound FIN is not cancellation of the server's outbound media stream.
struct TelegramHalfClosedHTTPTests {
    @Test func clientCanFinishSendingRequestAndStillReceiveMediaBody() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let payload = Data("half-closed client still receives these media bytes".utf8)
        try payload.write(to: path); defer { try? FileManager.default.removeItem(at: path) }
        let size = Int64(payload.count)
        let file = TelegramJSON.request("file", ["id": .integer(1), "size": .integer(size), "local": .object(["path": .string(path.path), "is_downloading_completed": .bool(true), "downloaded_size": .integer(size)])])
        let transport = DelayedPlaybackTransport(file: file, size: size)
        let media = TelegramMedia(chatID: 1, messageID: 1, fileID: 1, name: "fixture.mkv", caption: "", date: .now, size: size, duration: 1, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)
        let server = try TelegramStreamServer(transport: transport, media: media); defer { server.stop() }
        let url = try await server.start(filename: media.name)
        let response = try await halfClosedHTTPGet(url)
        let separator = try #require(response.range(of: Data("\r\n\r\n".utf8)))
        #expect(response[separator.upperBound...] == payload)
    }
}

private func halfClosedHTTPGet(_ url: URL) async throws -> Data {
    let connection = NWConnection(host: NWEndpoint.Host(url.host!), port: NWEndpoint.Port(rawValue: UInt16(url.port!))!, using: .tcp)
    defer { connection.cancel() }
    let timeout = Task { try await Task.sleep(for: .seconds(5)); connection.cancel() }
    defer { timeout.cancel() }
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: connection.stateUpdateHandler = nil; done.resume()
            case .failed(let error): connection.stateUpdateHandler = nil; done.resume(throwing: error)
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "half-closed-fixture"))
    }
    let request = Data("GET \(url.path) HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-\r\nConnection: close\r\n\r\n".utf8)
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        connection.send(content: request, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
            if let error { done.resume(throwing: error) } else { done.resume() }
        })
    }
    var response = Data()
    while true {
        let part: (Data, Bool) = try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, complete, error in
                if let error { done.resume(throwing: error) } else { done.resume(returning: (data ?? Data(), complete)) }
            }
        }
        response.append(part.0)
        if part.1 { return response }
    }
}

private actor DelayedPlaybackTransport: TelegramTransport {
    nonisolated let updates = AsyncStream<TelegramJSON> { $0.finish() }
    let file: TelegramJSON
    let size: Int64
    init(file: TelegramJSON, size: Int64) { self.file = file; self.size = size }
    func request(_ query: TelegramJSON, timeout: TimeInterval) async throws -> TelegramJSON {
        try await Task.sleep(for: .milliseconds(100))
        return query.type == "getFile" ? file : .request("fileDownloadedPrefixSize", ["size": .integer(size)])
    }
}

struct TelegramMissingCacheTests {
    @Test func staleDownloadedMetadataIsResetWhenBackingFileHasDisappeared() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let payload = Data("newly downloaded bytes".utf8)
        try payload.write(to: path); defer { try? FileManager.default.removeItem(at: path) }
        let transport = MissingPlaybackCacheTransport(path: path.path, size: Int64(payload.count))
        let reader = TelegramFileReader(transport: transport, fileID: 1, bufferTimeout: 3)
        let bytes = try await reader.read(offset: 0, count: payload.count)
        #expect(bytes == payload)
        #expect(await transport.reset)
    }
    @Test func relocatedCachePathResolvesInsideCurrentContainer() throws {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "VelagramTelegram")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let name = "relocation-test-" + UUID().uuidString
        let target = root.appending(path: name)
        try Data([1,2,3]).write(to: target); defer { try? FileManager.default.removeItem(at: target) }
        #expect(TelegramFileReader.readablePath("/old-container/Library/Caches/VelagramTelegram/" + name) == target.path)
        #expect(TelegramFileReader.readablePath("/old/VelagramTelegram/../../not-a-cache-file") == nil)
    }
}
private actor MissingPlaybackCacheTransport: TelegramTransport {
    nonisolated let updates = AsyncStream<TelegramJSON> { $0.finish() }
    var reset = false
    let path: String
    let size: Int64
    init(path: String, size: Int64) { self.path = path; self.size = size }
    func request(_ query: TelegramJSON, timeout: TimeInterval) async throws -> TelegramJSON {
        if query.type == "deleteFile" { reset = true; return .request("ok") }
        if query.type == "getFileDownloadedPrefixSize" { return .request("fileDownloadedPrefixSize", ["size": .integer(size)]) }
        return .request("file", ["id": .integer(1), "size": .integer(size), "local": .object([
            "path": .string(reset ? path : "/missing-" + UUID().uuidString), "downloaded_size": .integer(size), "is_downloading_completed": .bool(true)])])
    }
}

struct TelegramReadAheadTests {
    @Test @MainActor func halfDownloadedEpisodePlaysCachedBytesAndSeeksWithoutDiscardingThem() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let half = 4_194_304
        let payload = Data(repeating: 0x32, count: half) + Data(repeating: 0x91, count: half)
        try payload.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        let transport = SharedPartialDownloadTransport(path: url.path, size: Int64(payload.count))
        let downloads = TelegramDownloads()
        downloads.active[1] = TelegramMedia(chatID: 1, messageID: 1, fileID: 1, name: "episode.mkv", caption: "", date: .now, size: Int64(payload.count), duration: 100, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)
        let reader = TelegramFileReader(transport: transport, fileID: 1, bufferTimeout: 3, downloads: downloads)
        #expect(try await reader.read(offset: 0, count: 1024) == payload.prefix(1024))
        #expect(await transport.offsets.isEmpty)
        let seek: Int64 = 6_291_456
        #expect(try await reader.read(offset: seek, count: 1024) == payload[Int(seek)..<(Int(seek) + 1024)])
        #expect(await transport.offsets == [seek])
        #expect(try await reader.read(offset: 0, count: 1024) == payload.prefix(1024))
        await downloads.endPlayback(transport: transport, fileID: 1, owner: reader.downloadOwner)
        #expect(await transport.offsets == [seek])
        #expect(await transport.destructiveCalls.isEmpty)
        #expect(downloads.active[1] != nil)
    }
    @Test func sequentialCachedReadsDoNotWaitForTDLibPerHTTPChunk() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let payload = Data(repeating: 0x5A, count: 8_388_608)
        try payload.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        let transport = ReadAheadTransport(path: url.path, size: Int64(payload.count), completed: true)
        let reader = TelegramFileReader(transport: transport, fileID: 1)
        for offset in stride(from: 0, to: payload.count, by: 262_144) {
            let bytes = try await reader.read(offset: Int64(offset), count: 262_144)
            #expect(bytes == payload[offset..<(offset + 262_144)])
        }
        #expect(await transport.fileQueries == 1, "32 cached chunks must not incur 32 TDLib round trips.")
        #expect(await transport.prefixQueries == 0, "A completed file needs no prefix queries.")
    }

    @Test func partialCacheDownloadsContinuouslyAndPrioritizesUncachedSeeks() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let size = 24_117_248
        let payload = Data(repeating: 0x36, count: size)
        try payload.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        let transport = ReadAheadTransport(path: url.path, size: Int64(size), completed: false)
        let reader = TelegramFileReader(transport: transport, fileID: 1, bufferTimeout: 3)
        // The file exists in full on disk, but TDLib initially confirms only
        // 1 MB. Reads beyond that prefix must request bytes, not trust file size.
        _ = try await reader.read(offset: 0, count: 262_144)
        #expect(await transport.downloadOffsets == [0])
        _ = try await reader.read(offset: 14_155_776, count: 262_144)
        #expect(await transport.downloadOffsets == [0], "Reading near the former 16 MB boundary must not restart a continuous download.")
        _ = try await reader.read(offset: 22_020_096, count: 262_144)
        #expect(await transport.downloadOffsets == [0, 22_020_096], "An unconfirmed seek must still prioritize the missing bytes.")
        #expect(await transport.downloadLimits == [0, 0], "Playback downloads must not auto-stop at a finite chunk boundary.")
    }
}

private actor ReadAheadTransport: TelegramTransport {
    nonisolated let updates = AsyncStream<TelegramJSON> { $0.finish() }
    let path: String
    let size: Int64
    let completed: Bool
    var fileQueries = 0
    var prefixQueries = 0
    var downloadOffsets: [Int64] = []
    var downloadLimits: [Int64] = []
    private var confirmedEnd: Int64 = 1_048_576
    init(path: String, size: Int64, completed: Bool) { self.path = path; self.size = size; self.completed = completed }
    func request(_ query: TelegramJSON, timeout: TimeInterval) async throws -> TelegramJSON {
        switch query.type {
        case "getFile":
            fileQueries += 1
            return .request("file", ["id": .integer(1), "size": .integer(size), "local": .object([
                "path": .string(path), "is_downloading_completed": .bool(completed),
                "is_downloading_active": .bool(true), "downloaded_size": .integer(confirmedEnd)])])
        case "getFileDownloadedPrefixSize":
            prefixQueries += 1
            return .request("fileDownloadedPrefixSize", ["size": .integer(max(0, confirmedEnd - (query["offset"].int64 ?? 0)))])
        case "downloadFile":
            let offset = query["offset"].int64 ?? 0
            downloadOffsets.append(offset)
            downloadLimits.append(query["limit"].int64 ?? -1)
            // Simulate progress while leaving the file's tail unconfirmed.
            confirmedEnd = min(size, offset + 16_777_216)
            return .request("ok")
        default: return .request("ok")
        }
    }
}

struct MatroskaCaptionCacheTests {
    @Test(arguments: ["TelegramInteraction", "TelegramStyledCaptions"])
    func extractsEmbeddedTextWithoutVideoDecoderStyling(_ name: String) async throws {
        let url = try #require(Bundle(for: TelegramFixtureBundle.self).url(forResource: name, withExtension: "mkv"))
        let size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let reader = MatroskaCaptionCache()
        let cues = try #require(try await reader.captions(path: url.path, offset: 0, prefix: size, position: 0, trackIndex: 0))
        #expect(!cues.isEmpty)
        #expect(cues.allSatisfy { $0.startTime >= 0 && $0.endTime > $0.startTime })
        #expect(cues.allSatisfy { !$0.text.contains("{\\") && !$0.text.contains("Default,") })
    }
}

struct PlaybackRoutingTests {
    private func media(name: String, mime: String = "", url: String? = nil) -> TelegramMedia {
        TelegramMedia(chatID: 0, messageID: 1, fileID: nil, name: name, caption: "", date: .now,
                      size: 0, duration: 0, mimeType: mime, thumbnailFileID: nil, kind: .video,
                      remoteURL: url.flatMap(URL.init(string:)))
    }

    @Test func nativeRoutingRecognizesURLAndMIME() {
        #expect(TelegramPlayerSession.prefersNative(media(name: "Episode", url: "https://example.com/movie.MP4?token=1")))
        #expect(TelegramPlayerSession.prefersNative(media(name: "Episode", mime: "Video/MP4; codecs=avc1")))
        #expect(TelegramPlayerSession.prefersNative(media(name: "movie.MP4")))
        #expect(!TelegramPlayerSession.prefersNative(media(name: "movie.mkv", mime: "video/mp4")))
        #expect(!TelegramPlayerSession.prefersNative(media(name: "Episode", url: "https://example.com/movie.webm")))
    }

    @Test func externalPlayerURLsPreserveSignedQuery() throws {
        let source = try #require(URL(string: "https://example.com/movie.mp4?token=a%2Bb&name=two%20words#chapter"))
        for player in ExternalVideoPlayer.allCases {
            let url = try #require(player.playURL(source))
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(components.queryItems?.first(where: { $0.name == "url" })?.value == source.absoluteString)
            #expect(player.playURL(URL(fileURLWithPath: "/private/movie.mp4")) == nil)
        }
    }
}

@MainActor private final class LevelPanFixture: UIPanGestureRecognizer {
    var testVelocity = CGPoint(x: 0, y: -100)
    var testPoint = CGPoint(x: 320, y: 300)
    override func velocity(in view: UIView?) -> CGPoint { testVelocity }
    override func location(in view: UIView?) -> CGPoint { testPoint }
}

struct PlayerOverhaulUnitTests {
    @MainActor @Test func levelPanYieldsToSpeedHoldAndControlsLock() {
        let gestures = PlayerGestureCoordinator()
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let pan = LevelPanFixture()
        view.addGestureRecognizer(pan)
        #expect(gestures.gestureRecognizerShouldBegin(pan))
        pan.testVelocity = CGPoint(x: 100, y: 20)
        #expect(!gestures.gestureRecognizerShouldBegin(pan))
        pan.testVelocity = CGPoint(x: 0, y: -100)
        gestures.canAdjustLevels = false
        #expect(!gestures.gestureRecognizerShouldBegin(pan))
        gestures.canAdjustLevels = true
        gestures.handleHold(state: .began, at: .zero)
        #expect(!gestures.gestureRecognizerShouldBegin(pan))
        gestures.handleHold(state: .ended, at: .zero)
        #expect(gestures.gestureRecognizerShouldBegin(pan))
        pan.testPoint = CGPoint(x: 320, y: 760)
        #expect(!gestures.gestureRecognizerShouldBegin(pan))
    }

    @Test func levelGesturesUsePhysicalSidesAndClampValues() {
        let size = CGSize(width: 400, height: 800)
        #expect(PlayerGestureLevel.target(at: CGPoint(x: 80, y: 300), size: size) == .brightness)
        #expect(PlayerGestureLevel.target(at: CGPoint(x: 320, y: 300), size: size) == .volume)
        #expect(PlayerGestureLevel.target(at: CGPoint(x: 200, y: 300), size: size) == nil)
        #expect(PlayerGestureLevel.target(at: CGPoint(x: 10, y: 300), size: size) == nil)
        #expect(abs(PlayerGestureLevel.adjusted(0.4, delta: 0.2) - 0.6) < 0.001)
        #expect(PlayerGestureLevel.adjusted(0.4, delta: 2) == 1)
        #expect(PlayerGestureLevel.adjusted(0.4, delta: -2) == 0)
    }

    @MainActor @Test func holdDragTracksProgressAndCommitsOncePerTouch() {
        let gestures = PlayerGestureCoordinator()
        var holds: [Bool] = []
        var progress: CGFloat = 0
        var commits = 0
        gestures.onHold = { holds.append($0) }
        gestures.onHoldDrag = { progress = $0 }
        gestures.onHoldSwipe = { commits += 1 }
        gestures.handleHold(state: .began, at: .zero)
        gestures.handleHold(state: .changed, at: CGPoint(x: 0, y: 36))
        #expect(progress == 0.5)
        #expect(commits == 0)
        gestures.handleHold(state: .changed, at: CGPoint(x: 100, y: 72))
        #expect(progress == 0)
        gestures.handleHold(state: .changed, at: CGPoint(x: 0, y: 72))
        gestures.handleHold(state: .changed, at: CGPoint(x: 0, y: 100))
        #expect(commits == 1)
        gestures.handleHold(state: .ended, at: .zero)
        #expect(progress == 0)
        #expect(holds == [true, false])
        gestures.handleHold(state: .began, at: .zero)
        gestures.handleHold(state: .changed, at: CGPoint(x: 0, y: -90))
        #expect(progress == 0)
        gestures.handleHold(state: .cancelled, at: .zero)
        #expect(commits == 1)
    }

    @MainActor @Test func firstTapIsSynchronousAndDoubleTapTogglesOverlayOnlyOnce() {
        let gestures = PlayerGestureCoordinator()
        var visible = false
        var skips: [CGFloat] = []
        gestures.onTap = { visible.toggle() }
        gestures.onDoubleTap = { skips.append($0) }
        let start = ProcessInfo.processInfo.systemUptime
        gestures.handleTap(at: CGPoint(x: 90, y: 30), time: start, width: 100)
        #expect(visible) // Must already be delivered, without a timer/run-loop hop.
        #expect(ProcessInfo.processInfo.systemUptime - start < 0.1)
        gestures.handleTap(at: CGPoint(x: 90, y: 30), time: start + 0.1, width: 100)
        #expect(visible)
        #expect(skips == [0.9])
        gestures.handleTap(at: CGPoint(x: 50, y: 30), time: start + 1, width: 100)
        #expect(!visible)
    }

    @Test(arguments: [1.0, 1.25, 1.5, 2.0]) func speedUsesMediaAdvancement(rate: Double) throws {
        var meter = PlaybackSpeedMeter()
        var result: Double?
        for tick in 0...45 {
            let wall = Double(tick) * 0.2
            result = meter.sample(mediaTime: wall * rate, uptime: wall, requestedRate: rate, stable: true) ?? result
        }
        #expect(abs(try #require(result) - rate) < 0.001)
        #expect(meter.sample(mediaTime: 99, uptime: 7, requestedRate: rate, stable: true) == nil)
        #expect(meter.sample(mediaTime: 100, uptime: 8, requestedRate: rate, stable: false) == nil)
        #expect(meter.sample(mediaTime: 100, uptime: 20, requestedRate: rate, stable: true) == nil)
    }

    @Test func speedDoesNotTreatAcknowledgementAsSuccess() throws {
        var meter = PlaybackSpeedMeter()
        var measured: Double?
        for second in 0...10 {
            measured = meter.sample(mediaTime: Double(second), uptime: Double(second), requestedRate: 2, stable: true) ?? measured
        }
        #expect(try #require(measured) == 1)
    }

    @Test func indexedCaptionsKeepLongOverlapsAndSeekBackwards() {
        let cues = [SubtitleCue(startTime: 0, endTime: 1000, text: "שלום")]
            + (1...500).map { SubtitleCue(startTime: Double($0), endTime: Double($0) + 0.5, text: "cue \($0)") }
        let index = PlaybackCaptionIndex(cues: cues)
        for time in [0.0, 1.2, 499.2, 501, 1000, 30.3, -1] {
            #expect(index.text(at: time) == CaptionTimeline.text(at: time, cues: cues))
        }
    }

    @MainActor @Test func orderedProgressSnapshotsPreserveLegacyEncoding() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = PlaybackProgressWriter()
        let url = root.appending(path: "progress.json")
        for second in 0...40 {
            writer.write(["fixture": DirectProgress(position: Double(second), duration: 100, updated: Date(timeIntervalSince1970: 0))], to: url)
        }
        await writer.flush()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode([String: DirectProgress].self, from: Data(contentsOf: url))
        #expect(restored["fixture"]?.position == 40)
        #expect(restored["fixture"]?.updated == Date(timeIntervalSince1970: 0))
    }
}

private actor SharedPartialDownloadTransport: TelegramTransport {
    nonisolated let updates = AsyncStream<TelegramJSON> { $0.finish() }
    let path: String
    let size: Int64
    var offsets: [Int64] = []
    var destructiveCalls: [String] = []
    init(path: String, size: Int64) { self.path = path; self.size = size }
    func request(_ query: TelegramJSON, timeout: TimeInterval) async throws -> TelegramJSON {
        switch query.type {
        case "getFile":
            return .request("file", ["id": .integer(1), "size": .integer(size), "local": .object([
                "path": .string(path), "is_downloading_completed": .bool(false), "is_downloading_active": .bool(true), "downloaded_size": .integer(size / 2)])])
        case "getFileDownloadedPrefixSize":
            let offset = query["offset"].int64 ?? 0
            let end = offset < size / 2 ? size / 2 : (offsets.contains(where: { $0 <= offset }) ? size : offset)
            return .request("fileDownloadedPrefixSize", ["size": .integer(max(0, end - offset))])
        case "downloadFile": offsets.append(query["offset"].int64 ?? 0); return .request("ok")
        case "deleteFile", "cancelDownloadFile": destructiveCalls.append(query.type); return .request("ok")
        default: return .request("ok")
        }
    }
}


private actor NativeMP4FixtureTransport: TelegramTransport {
    nonisolated let updates = AsyncStream<TelegramJSON> { $0.finish() }
    let url: URL
    let size: Int64
    let fileID: Int64
    var downloads = 0
    var ranges: [Range<Int64>]

    init(url: URL, size: Int64, fileID: Int, mode: String) {
        self.fileID = Int64(fileID)
        self.url = url
        self.size = size
        ranges = mode == "partial" ? [0..<128] : []
    }

    func request(_ query: TelegramJSON, timeout: TimeInterval) async throws -> TelegramJSON {
        let offset = query["offset"].int64 ?? 0
        if query.type == "downloadFile" {
            downloads += 1
            ranges.append(offset..<min(size, offset + 65_536))
        }
        if query.type == "getFileDownloadedPrefixSize" {
            let end = ranges.filter { $0.contains(offset) }.map(\.upperBound).max() ?? offset
            return .request("fileDownloadedPrefixSize", ["size": .integer(end - offset)])
        }
        return .request("file", ["id": .integer(fileID), "size": .integer(size), "local": .object([
            "path": .string(url.path), "is_downloading_completed": .bool(false),
            "is_downloading_active": .bool(false)
        ])])
    }
}
