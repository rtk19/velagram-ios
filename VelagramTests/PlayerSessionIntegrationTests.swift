import Foundation
import SwiftUI
import UIKit
import Testing
import AVFoundation
import AVKit
import VLCKit
@testable import Velagram

private final class PlayerFixtureBundle: NSObject {}
@Suite(.serialized)
struct PlayerSessionIntegrationTests {
    @MainActor @Test func mp4UsesApplePlayerControlsAndPreservesSpeedThroughPiP() async throws {
        let session = try session(container: "mp4")
        session.resumePlayback = false
        let controls = session.nativeControls()
        #expect(controls.showsPlaybackControls)
        #expect(controls.allowsPictureInPicturePlayback)
        #expect(controls.canStartPictureInPictureAutomaticallyFromInline)
        #expect(controls.player === session.nativePlayer)
        session.beginPresentation()
        defer { session.stop() }
        for _ in 0..<80 where session.opening { try await Task.sleep(for: .milliseconds(50)) }
        let item = try #require(session.nativePlayer.currentItem)
        session.setRate(1.25)
        session.beginTemporarySpeed(); session.toggleSpeedLock()
        controls.playerViewControllerWillStartPictureInPicture(controls)
        session.handleScenePhase(.inactive); session.handleScenePhase(.background)
        session.presentationDisappeared()
        #expect(session.nativePlayer.currentItem === item)
        #expect(session.speedLocked && session.requestedRate == 2)
        session.nativePlayer.defaultRate = 1; session.nativePlayer.rate = 1
        controls.playerViewControllerWillStopPictureInPicture(controls)
        session.handleScenePhase(.active)
        controls.playerViewControllerDidStopPictureInPicture(controls)
        #expect(session.nativePlayer.currentItem === item)
        #expect(session.nativePlayer.defaultRate == 2)
        #expect(session.nativePlayer.rate == 2)
        #expect(session.nativeControls() === controls)
        session.stop()
        #expect(session.nativePlayer.currentItem == nil)
        #expect(controls.player == nil)
    }

    @MainActor @Test func openingAnotherPlayerRetiresThePreviousEngine() async throws {
        let first = try session(container: "mkv"), second = try session(container: "mp4")
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        first.player.drawable = surface
        first.resumePlayback = false; second.resumePlayback = false
        let firstTask = Task { await first.start() }
        defer { firstTask.cancel(); first.stop() }
        for _ in 0..<150 where first.opening { try await Task.sleep(for: .milliseconds(100)) }
        #expect(first.failure == nil)
        #expect(first.player.isPlaying)
        let secondTask = Task { await second.start() }
        defer { secondTask.cancel(); second.stop() }
        for _ in 0..<150 where second.opening { try await Task.sleep(for: .milliseconds(100)) }
        #expect(second.failure == nil)
        #expect(first.lifecycle == .stopped || first.lifecycle == .stopping)
        #expect(!first.player.isPlaying)
        #expect(first.nativePlayer.currentItem == nil)
        #expect(second.nativePlayer.currentItem != nil)
        // Repeated cleanup from the old presentation must not close its successor.
        first.stop()
        #expect(second.nativePlayer.currentItem != nil)
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["VELAGRAM_LIVE_STREAMS"] == "1"))
    func actualDeviceCatchupSeeksAcrossArchive() async throws {
        // Explicitly opt in: uses the signed app's existing account on the phone.
        // Credentials and archive URLs stay on-device and out of test output.
        let store = VelagramStore.shared
        let channels = store.liveChannels.filter { $0.supportsCatchup }
        let channel = try #require(channels.first(where: { $0.name.contains("ספורט 5") }) ?? channels.first)
        let program = try #require(store.schedule(channel).last(where: {
            $0.end < .now && $0.end.timeIntervalSince($0.start) > 7200 && store.catchup(channel, program: $0) != nil
        }))
        let replay = try #require(store.catchup(channel, program: program))
        let media = TelegramMedia(chatID: 0, messageID: 0, fileID: nil, name: "archive.ts", caption: "", date: .now,
            size: 0, duration: Int(program.end.timeIntervalSince(program.start)), mimeType: "video/ts", thumbnailFileID: nil, kind: .video, remoteURL: replay.url)
        let session = TelegramPlayerSession(media: media, store: TelegramStore(transport: TelegramFixtureTransport()), queue: [], rememberPlayback: false)
        session.catchup = replay; session.resumePlayback = false; session.sourceHeaders = replay.headers
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        session.player.drawable = surface
        let task = Task { await session.start() }
        defer { task.cancel(); session.stop() }
        for _ in 0..<200 where session.opening || session.position < 1 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(session.failure == nil)
        #expect(session.player.isPlaying)
        for target in [4198.0, 1800.0, 1815.0] {
            session.seek(target)
            session.player.drawable = surface
            for _ in 0..<300 where session.opening { try await Task.sleep(for: .milliseconds(100)) }
            #expect(!session.opening)
            #expect(session.failure == nil)
            let frames = session.player.media?.statistics.decodedVideo ?? 0
            try await Task.sleep(for: .seconds(5))
            #expect(session.position >= target && session.position < target + 25)
            #expect((session.player.media?.statistics.decodedVideo ?? 0) > frames)
            #expect(session.player.isPlaying)
        }
        session.pause(); session.seek(900)
        session.player.drawable = surface
        for _ in 0..<300 where session.opening { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .seconds(1))
        #expect(session.userPaused)
        #expect(!session.player.isPlaying)
        #expect(session.position >= 900 && session.position < 905)
        session.play()
        session.seek(2400); session.seek(3600)
        session.player.drawable = surface
        for _ in 0..<300 where session.opening { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .seconds(5))
        #expect(session.position >= 3600 && session.position < 3625)
        #expect(session.player.isPlaying)
        #expect(session.duration == program.end.timeIntervalSince(program.start))
    }
    @MainActor @Test(arguments: [Float(1), 1.25, 1.5, 2], [false, true])
    func measuresActualMKVSpeed(requested: Float, streamed: Bool) async throws {
        let local = try session(container: "mkv")
        var media = local.current
        var server: TelegramStreamServer?
        if streamed {
            let url = try #require(media.remoteURL)
            let size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            let streamMedia = TelegramMedia(chatID: -42, messageID: -42, fileID: 1, name: url.lastPathComponent, caption: "", date: .now,
                size: size, duration: 30, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)
            let transport = TelegramFixtureTransport { query in
                if query.type == "getFile" { return .request("file", ["id": .integer(1), "size": .integer(size), "local": .object([
                    "path": .string(url.path), "is_downloading_completed": .bool(true), "downloaded_size": .integer(size)])]) }
                return .request("fileDownloadedPrefixSize", ["size": .integer(size)])
            }
            let bridge = try TelegramStreamServer(transport: transport, media: streamMedia)
            server = bridge
            media = TelegramMedia(chatID: -42, messageID: -42, fileID: nil, name: url.lastPathComponent, caption: "", date: .now,
                size: size, duration: 30, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: try await bridge.start(filename: url.lastPathComponent))
        }
        let player = TelegramPlayerSession(media: media, store: TelegramStore(transport: TelegramFixtureTransport()), queue: [], rememberPlayback: false)
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        player.player.drawable = surface; player.resumePlayback = false
        let task = Task { await player.start() }
        for _ in 0..<150 where player.opening { try await Task.sleep(for: .milliseconds(100)) }
        player.pause(); player.setRate(requested); player.play()
        for _ in 0..<200 where player.effectiveRate == nil && player.failure == nil { try await Task.sleep(for: .milliseconds(100)) }
        let actual = player.effectiveRate
        if actual == nil { print("MKV_NO_WINDOW state=\(player.player.state.rawValue) media=\(player.position) duration=\(player.duration) buffering=\(player.buffering) paused=\(player.userPaused)") }
        let failure = player.failure
        if let failure { print("MKV_SESSION_FAILURE: " + failure) }
        task.cancel(); await player.close(); server?.stop()
        let measured = try #require(actual, "A stable media-clock window must be measured")
        print("MKV_EFFECTIVE_RATE requested=\(requested) measured=\(measured) http=\(streamed)")
        #expect(abs(measured - Double(requested)) <= Double(requested) * 0.1)
    }

    @MainActor @Test(arguments: [false, true])
    func matroskaRateTransitionsTakeEffectPromptly(streamed: Bool) async throws {
        let fixture = try session(container: "mkv")
        let url = try #require(fixture.current.remoteURL)
        let size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let transport = TelegramFixtureTransport { query in
            if query.type == "getFile" { return .request("file", ["id": .integer(1), "size": .integer(size), "local": .object([
                "path": .string(url.path), "is_downloading_completed": .bool(true), "downloaded_size": .integer(size)])]) }
            return .request("fileDownloadedPrefixSize", ["size": .integer(size)])
        }
        let source = TelegramMedia(chatID: -42, messageID: -42, fileID: 1, name: url.lastPathComponent, caption: "", date: .now,
            size: size, duration: 30, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)
        let server = streamed ? try TelegramStreamServer(transport: transport, media: source) : nil
        let playbackURL: URL
        if let server { playbackURL = try await server.start(filename: source.name) } else { playbackURL = url }
        let media = TelegramMedia(chatID: -42, messageID: -42, fileID: nil, name: url.lastPathComponent, caption: "", date: .now,
            size: size, duration: 30, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: playbackURL)
        let session = TelegramPlayerSession(media: media, store: TelegramStore(transport: transport), queue: [], rememberPlayback: false)
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        session.player.drawable = surface; session.resumePlayback = false
        let playback = Task { await session.start() }
        defer { playback.cancel(); session.stop(); server?.stop() }
        for _ in 0..<150 where session.opening || session.position < 1 { try await Task.sleep(for: .milliseconds(100)) }
        try #require(session.failure == nil)
        try #require(session.playing)
        session.setRate(1)
        for (name, target, action) in [
            ("hold", Float(2), { session.beginTemporarySpeed() }),
            ("release", Float(1), { session.endTemporarySpeed() }),
            ("menu-faster", Float(1.5), { session.setRate(1.5) }),
            ("menu-normal", Float(1), { session.setRate(1) }),
            ("hold-again", Float(2), { session.beginTemporarySpeed() }),
            ("menu-during-hold", Float(1.25), { session.setRate(1.25); session.endTemporarySpeed() }),
            ("paused-menu-resume", Float(1), { session.setRate(1); session.play() })
        ] {
            let wasPaused = name == "paused-menu-resume"
            if wasPaused {
                session.pause()
                for _ in 0..<40 where session.player.state != .paused { try await Task.sleep(for: .milliseconds(50)) }
                try #require(session.player.state == .paused)
            }
            let previousRate = wasPaused ? 0 : Double(session.requestedRate)
            let start = ProcessInfo.processInfo.systemUptime
            let initialMedia = Double(session.player.time.intValue) / 1000
            var samples = [(time: start, media: initialMedia)]
            action()
            var confirmed: Double?
            var mediaLag: Double?
            var consecutive = 0
            while ProcessInfo.processInfo.systemUptime - start < 5 {
                try await Task.sleep(for: .milliseconds(100))
                let now = ProcessInfo.processInfo.systemUptime
                let mediaTime = Double(session.player.time.intValue) / 1000
                samples.append((now, mediaTime))
                guard let first = samples.last(where: { now - $0.time >= 0.6 }) else { continue }
                let actual = (mediaTime - first.media) / (now - first.time)
                consecutive = abs(actual - Double(target)) <= Double(target) * 0.15 ? consecutive + 1 : 0
                if consecutive >= 2 {
                    confirmed = now - start
                    // VLC can extrapolate the old clock rate, then rebase when
                    // the audio master publishes its next timestamp. Once the
                    // new slope is verified, measure the media advancement lost
                    // to the old rate: Δmedia = oldRate*lag + newRate*(wall-lag).
                    // This measures queued playback lag rather than callback age.
                    mediaLag = (mediaTime - initialMedia - Double(target) * (now - start)) / (previousRate - Double(target))
                    break
                }
            }
            print("MKV_RATE_TRANSITION action=\(name) http=\(streamed) requested=\(target) confirmed_seconds=\(confirmed ?? -1) media_lag_seconds=\(mediaLag ?? -1)")
            let measuredLag = try #require(mediaLag, "The new media-clock slope must be observed")
            #expect(measuredLag.isFinite && measuredLag >= -0.25 && measuredLag <= 1.0, "Media advancement must reflect the new speed within one second")
        }
        playback.cancel(); await session.close()
    }

    @MainActor @Test func tenOpenCloseCyclesRetireDecodersAndIgnoreLateCallbacks() async throws {
        for _ in 0..<10 {
            let player = try session(container: "mkv")
            player.resumePlayback = false
            let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
            player.player.drawable = surface
            let task = Task { await player.start() }
            for _ in 0..<100 where player.opening { try await Task.sleep(for: .milliseconds(50)) }
            let before = ProcessInfo.processInfo.systemUptime
            player.stop(); player.stop()
            #expect(ProcessInfo.processInfo.systemUptime - before < 0.1)
            task.cancel(); await player.close()
            #expect(ProcessInfo.processInfo.systemUptime - before < 3)
            #expect(!player.player.isPlaying)
            #expect(player.player.drawable == nil)
            #expect(player.lifecycle == .stopped)
            player.rateDidChange(2, at: ProcessInfo.processInfo.systemUptime)
            player.bufferingDidChange(true); player.play()
            #expect(!player.playing)
            #expect(player.lifecycle == .stopped)
        }
    }

    @MainActor @Test func cancelledStartCannotResurrectClosedSession() async throws {
        let player = try session(container: "mkv")
        let task = Task { await player.start() }
        task.cancel(); player.stop()
        await task.value
        await player.close()
        #expect(player.lifecycle == .stopped)
        #expect(!player.playing)
        #expect(player.player.drawable == nil)
    }

    @MainActor @Test func dismissedQueueSwitchCannotReopenPlayback() async throws {
        let player = try session(container: "mkv")
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        player.player.drawable = surface
        let next = TelegramMedia(chatID: -42, messageID: -43, fileID: nil, name: player.current.name, caption: "", date: .now,
            size: 0, duration: 30, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: player.current.remoteURL)
        player.queue = [player.current, next]; player.resumePlayback = false
        let playback = Task { await player.start() }
        for _ in 0..<100 where player.opening { try await Task.sleep(for: .milliseconds(50)) }
        try #require(player.playing)
        let switching = Task { await player.playQueueNext() }
        await Task.yield()
        player.stop(); playback.cancel()
        await switching.value
        await player.close()
        #expect(player.lifecycle == .stopped)
        #expect(!player.playing)
        #expect(player.player.drawable == nil)
    }

    @MainActor @Test(arguments: ["mp4", "mkv"], [false, true])
    func appSwitchPreservesPlaybackSession(container: String, paused: Bool) async throws {
        let player = try session(container: container)
        player.resumePlayback = false
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        player.player.drawable = surface
        let task = Task { await player.start() }
        defer { task.cancel(); player.stop() }
        for _ in 0..<100 where player.position < 0.2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(player.position >= 0.2)
        if paused { player.pause() }
        let nativeItem = player.nativePlayer.currentItem
        let vlcPlayer = player.player
        player.handleScenePhase(.inactive)
        player.handleScenePhase(.background)
        player.handleScenePhase(.active)
        #expect(player.lifecycle != .stopping && player.lifecycle != .stopped)
        #expect(player.userPaused == paused)
        if player.useNative { #expect(player.nativePlayer.currentItem === nativeItem) }
        else {
            #expect(player.player === vlcPlayer)
            #expect((player.player.drawable as? UIView) === surface)
        }
        let position = player.position
        player.play()
        for _ in 0..<60 where player.position <= position + 0.1 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(player.position > position + 0.1)
        #expect(player.failure == nil)
    }

    @MainActor private func session(container: String) throws -> TelegramPlayerSession {
        let name = container == "mp4" ? "TelegramNativePlayback" : "TelegramInteraction"
        let url = try #require(Bundle(for: PlayerFixtureBundle.self).url(forResource: name, withExtension: container))
        let media = TelegramMedia(chatID: -42, messageID: -42, fileID: nil, name: url.lastPathComponent, caption: "", date: .now,
            size: 0, duration: container == "mp4" ? 4 : 30, mimeType: "video/\(container)", thumbnailFileID: nil, kind: .video, remoteURL: url)
        return TelegramPlayerSession(media: media, store: TelegramStore(transport: TelegramFixtureTransport()), queue: [], rememberPlayback: false)
    }
    @MainActor @Test func catchupUsesProgramTimelineAndEndsAtItsBoundary() async throws {
        let session = try session(container: "mp4")
        let start = Date.now.addingTimeInterval(-3600)
        let program = GuideProgram(channelID: "fixture", title: "Replay", summary: "", start: start, end: start.addingTimeInterval(2))
        var replay = LiveChannel(id: "fixture-replay", name: "Replay", url: try #require(session.current.remoteURL), group: "Tests")
        replay.catchupContext = CatchupContext(channelID: "fixture-channel", program: program)
        session.catchup = replay
        session.resumePlayback = false
        #expect(session.progressID == "iptv:fixture-replay")
        let task = Task { await session.start() }
        defer { task.cancel(); session.stop() }
        for _ in 0..<80 where !session.playbackEnded { try await Task.sleep(for: .milliseconds(100)) }
        #expect(session.duration == 2)
        #expect(session.playbackEnded)
        #expect(session.position <= 2)
    }
    @MainActor @Test func nativeLockedSpeedSurvivesPauseAndResume() async throws {
        try await verifyLockedDoubleSpeedSurvivesPauseAndResume(container: "mp4")
    }
    @MainActor @Test func nativeSpeedRecoversFromTransportRateReset() async throws {
        let session = try session(container: "mp4")
        let task = Task { await session.start() }
        defer { task.cancel(); session.stop() }
        for _ in 0..<80 where session.position < 0.4 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(session.useNative && session.playing)
        session.setRate(1.5)
        // A receiver/transport can restore rate independently of defaultRate.
        session.nativePlayer.rate = 1
        for _ in 0..<30 where session.nativePlayer.rate != 1.5 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.nativePlayer.rate == 1.5)
        session.beginTemporarySpeed()
        session.nativePlayer.defaultRate = 1
        session.nativePlayer.rate = 1
        for _ in 0..<30 where session.nativePlayer.rate != 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.temporaryRate)
        #expect(session.rate == 1.5)
        #expect(session.nativePlayer.rate == 2)
        session.releaseTemporarySpeed()
        #expect(session.nativePlayer.rate == 1.5)
        session.pause()
        session.setRate(1.25)
        #expect(session.nativePlayer.rate == 0)
        session.play()
        #expect(session.nativePlayer.rate == 1.25)
    }
    @MainActor @Test func vlcLockedSpeedSurvivesPauseAndResume() async throws {
        try await verifyLockedDoubleSpeedSurvivesPauseAndResume(container: "mkv")
    }
    @MainActor private func verifyLockedDoubleSpeedSurvivesPauseAndResume(container: String) async throws {
        let session = try session(container: container)
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        if container == "mkv" { session.player.drawable = surface }
        let task = Task { await session.start() }
        defer { task.cancel(); session.stop() }
        for _ in 0..<80 where session.position < 0.4 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(session.playing)
        session.setRate(1.25)
        session.beginTemporarySpeed(); session.toggleSpeedLock(); session.releaseTemporarySpeed()
        session.handleScenePhase(.inactive)
        session.handleScenePhase(.background)
        #expect(session.speedLocked)
        #expect(session.requestedRate == 2)
        if session.useNative { session.nativePlayer.defaultRate = 1; session.nativePlayer.rate = 1 }
        session.handleScenePhase(.active)
        for _ in 0..<20 where session.engineAcknowledgedRate != 2 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(session.speedLocked)
        #expect(session.engineAcknowledgedRate == 2)
        for _ in 0..<2 {
            session.pause()
            #expect(session.speedLocked)
            #expect(session.requestedRate == 2)
            #expect(session.rate == 1.25)
            try await Task.sleep(for: .milliseconds(200))
            session.play()
            for _ in 0..<30 where abs(session.engineAcknowledgedRate - 2) > 0.01 { try await Task.sleep(for: .milliseconds(50)) }
            #expect(session.speedLocked)
            #expect(session.engineAcknowledgedRate == 2)
        }
        if session.useNative {
            // AVKit's own buttons bypass session.pause/play and use defaultRate.
            session.nativePlayer.pause(); session.nativePlayer.play()
            for _ in 0..<20 where session.nativePlayer.rate != 2 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(session.nativePlayer.defaultRate == 2)
            #expect(session.nativePlayer.rate == 2)
            #expect(session.speedLocked)
        }
        session.toggleSpeedLock()
        #expect(!session.speedLocked)
        #expect(session.requestedRate == 1.25)
        session.beginTemporarySpeed(); session.pause()
        #expect(!session.temporaryRate)
        session.play()
        for _ in 0..<30 where abs(session.engineAcknowledgedRate - 1.25) > 0.01 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.engineAcknowledgedRate == 1.25)
    }
    @MainActor @Test func nativeEnginePlaysWithTracksAndRestoresTemporarySpeed() async throws {
        let session = try session(container: "mp4")
        let task = Task { await session.start() }
        defer { task.cancel(); session.stop() }
        for _ in 0..<60 where session.position < 0.4 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(session.useNative)
        #expect(session.position >= 0.4)
        #expect(!session.audioTracks.isEmpty)
        #expect(!session.textTracks.isEmpty)
        session.setRate(1.25); session.beginTemporarySpeed()
        #expect(session.nativePlayer.defaultRate == 2)
        #expect(session.temporaryRate)
        #expect(session.nativePlayer.rate == 2)
        session.endTemporarySpeed()
        #expect(session.nativePlayer.rate == 1.25)
        #expect(session.nativePlayer.defaultRate == 1.25)
        #expect(session.rate == 1.25)
        session.beginTemporarySpeed(); session.toggleSpeedLock()
        session.releaseTemporarySpeed()
        #expect(session.speedLocked)
        #expect(session.nativePlayer.defaultRate == 2)
        #expect(session.temporaryRate)
        #expect(session.nativePlayer.rate == 2)
        session.toggleSpeedLock()
        #expect(!session.speedLocked)
        #expect(!session.temporaryRate)
        #expect(session.nativePlayer.rate == 1.25)
        #expect(session.nativePlayer.defaultRate == 1.25)
        session.beginTemporarySpeed(); session.toggleSpeedLock(); session.setRate(1.5)
        #expect(!session.speedLocked)
        #expect(session.nativePlayer.rate == 1.5)
        session.setRate(2); session.beginTemporarySpeed(); session.toggleSpeedLock()
        #expect(!session.temporaryRate)
        #expect(session.nativePlayer.rate == 1)
        session.beginTemporarySpeed(); session.pause()
        #expect(!session.speedLocked)
        session.beginTemporarySpeed()
        #expect(!session.temporaryRate)
        #expect(session.nativePlayer.rate == 0)
    }
    @MainActor @Test func matroskaUsesOneClockAndExposesTracksTimingAndPiPBridge() async throws {
        let session = try session(container: "mkv")
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let adapter = VLCPiPMediaController(); adapter.session = session
        session.pipAdapter = adapter; session.player.drawable = surface
        let task = Task { await session.start() }
        defer { task.cancel(); session.stop() }
        for _ in 0..<80 where session.position < 0.5 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!session.useNative)
        #expect(session.position >= 0.5)
        #expect(!session.audioTracks.isEmpty)
        #expect(!session.textTracks.isEmpty)
        session.setRate(1.5); session.beginTemporarySpeed()
        for _ in 0..<20 where session.player.rate != 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.player.rate == 2)
        for _ in 0..<20 where session.appliedRate != 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.appliedRate == 2)
        session.endTemporarySpeed()
        for _ in 0..<20 where session.player.rate != 1.5 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.player.rate == 1.5)
        for _ in 0..<20 where session.appliedRate != 1.5 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(session.appliedRate == 1.5)
        session.setRate(1)
        session.audioDelay = 0.25; session.subtitleDelay = -0.5; session.applyTiming()
        #expect(session.player.currentAudioPlaybackDelay == 250_000)
        #expect(session.player.currentVideoSubTitleDelay == -500_000)
        session.seek(15)
        for _ in 0..<60 where Double(adapter.mediaTime()) / 1000 < 14 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(Double(adapter.mediaTime()) / 1000 >= 14)
        session.pause(); session.seek(10)
        try await Task.sleep(for: .milliseconds(700))
        #expect(!session.player.isPlaying)
        session.play()
        for _ in 0..<40 where session.position < 10.3 || session.position > 13 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(session.player.isPlaying)
        #expect(session.position >= 10.3 && session.position < 14)
        session.selectSubtitle(nil)
        session.setExternalSubtitles([SubtitleCue(startTime: 0, endTime: 30, text: "שלום — generated subtitle")], name: "Hebrew fixture")
        #expect(session.hasExternalSubtitles)
        #expect(session.subtitleName == "Hebrew fixture")
        try await Task.sleep(for: .milliseconds(300))
        #expect(session.subtitleText.contains("שלום"))
        #expect(session.player.textTracks.allSatisfy { !$0.isSelected })
    }
    @MainActor @Test(arguments: [false, true]) func fullHDAC3SurroundUsesDefaultVLCClock(streamed: Bool) async throws {
        let url = try #require(Bundle(for: PlayerFixtureBundle.self).url(forResource: "TelegramSurroundPlayback", withExtension: "mkv"))
        let size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let file = TelegramJSON.request("file", ["id": .integer(1), "size": .integer(size), "local": .object([
            "path": .string(url.path), "is_downloading_completed": .bool(true), "downloaded_size": .integer(size)])])
        let transport = TelegramFixtureTransport { _ in file }
        let source = TelegramMedia(chatID: -43, messageID: -43, fileID: 1, name: url.lastPathComponent, caption: "", date: .now,
            size: size, duration: 12, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)
        let server = streamed ? try TelegramStreamServer(transport: transport, media: source) : nil
        defer { server?.stop() }
        let playbackURL: URL
        if let server { playbackURL = try await server.start(filename: source.name) } else { playbackURL = url }
        let media = TelegramMedia(chatID: -43, messageID: -43, fileID: nil, name: url.lastPathComponent, caption: "", date: .now,
            size: size, duration: 12, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: playbackURL)
        let session = TelegramPlayerSession(media: media, store: TelegramStore(transport: TelegramFixtureTransport()), queue: [], rememberPlayback: false)
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180)); session.player.drawable = surface
        let task = Task { await session.start() }
        defer { task.cancel(); session.stop() }
        for _ in 0..<100 where session.position < 1.2 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!session.useNative)
        #expect(session.position >= 1.2)
        #expect(session.player.videoSize == CGSize(width: 1920, height: 1080))
        #expect(!session.audioTracks.isEmpty)
        let statistics = try #require(session.player.media?.statistics)
        #expect(statistics.decodedVideo > 0)
        #expect(statistics.decodedAudio > 0)
        #expect(statistics.lostAudioBuffers == 0)
        let initialPosition = session.position
        try await Task.sleep(for: .seconds(3))
        #expect(session.position >= initialPosition + 2, "Playback must continue after startup through the production session.")
        #expect(session.failure == nil)
        #expect(!session.buffering)
        #expect(session.player.media?.statistics.lostAudioBuffers == 0)
    }

}

@Suite("Catalog playback parity", .serialized)
struct CatalogPlaybackParityTests {
    @Test(arguments: [0.0, 900, 1739, 1740, 1799])
    func nextEpisodePromptOnlyAppearsInFinalMinute(position: Double) {
        #expect(PlaybackCompletionPolicy.shouldOfferNextEpisode(position: position, duration: 1800) == (position >= 1740))
        #expect(!PlaybackCompletionPolicy.shouldOfferNextEpisode(position: position, duration: .nan))
        #expect(!PlaybackCompletionPolicy.shouldOfferNextEpisode(position: position, duration: 0))
    }

    @MainActor @Test func doubleTapSkipPreferenceDefaultsAndClamps() throws {
        let suite = "skip-preference-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(PlaybackGesturePreferences.skipInterval(defaults: defaults) == 15)
        for value in [5.0, 10, 15, 30, 60] {
            defaults.set(value, forKey: PlaybackGesturePreferences.skipIntervalKey)
            #expect(PlaybackGesturePreferences.skipInterval(defaults: defaults) == value)
        }
        defaults.set(100.0, forKey: PlaybackGesturePreferences.skipIntervalKey)
        #expect(PlaybackGesturePreferences.skipInterval(defaults: defaults) == 60)
        defaults.set(0.0, forKey: PlaybackGesturePreferences.skipIntervalKey)
        #expect(PlaybackGesturePreferences.skipInterval(defaults: defaults) == 5)
    }

    @MainActor @Test func completionPromotesNextEpisodeWithoutOverwritingAnotherEpisode() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(directory: root)
        let show = MediaItem(id: "parity-show", providerID: "test", kind: .series, title: "Parity")
        func request(_ number: Int) -> PlaybackRequest {
            PlaybackRequest(media: show, episode: MediaEpisode(id: "parity-\(number)", providerID: "test", showID: show.id, seasonNumber: 1, number: number, title: nil, overview: nil, posterURL: nil))
        }
        let first = request(1), second = request(2), third = request(3)
        library.updateProgress(request: third, position: 300, duration: 1800)
        let media = TelegramMedia(chatID: 0, messageID: 0, fileID: nil, name: "episode.mp4", caption: "", date: .now, size: 0, duration: 1800, mimeType: "video/mp4", thumbnailFileID: nil, kind: .video, remoteURL: URL(string: "https://example.com/episode.mp4"))
        let session = TelegramPlayerSession(media: media, store: TelegramStore(transport: TelegramFixtureTransport()), queue: [], catalogRequest: first, library: library)
        session.nextCatalogRequest = second
        session.recordCatalogProgress(position: 1739, duration: 1800)
        #expect(!library.isWatched(first))
        session.recordCatalogProgress(position: 1740, duration: 1800)
        #expect(library.isWatched(first))
        #expect(!library.isWatched(second))
        #expect(library.resumePosition(for: third) == 300)
        #expect(library.progress.first?.episode?.id == second.episode?.id)
        session.recordCatalogProgress(position: 1750, duration: 1800)
        #expect(library.progress(for: first) == nil)
        #expect(library.resumePosition(for: third) == 300)
        session.nativePlayer.replaceCurrentItem(with: AVPlayerItem(url: URL(string: "https://example.com/episode.mp4")!))
        let next = session.prepareForNextCatalogEpisode()
        #expect(next == second)
        #expect(session.nativePlayer.currentItem == nil)
        #expect(session.nativePlayer.rate == 0)
        #expect(session.player.media == nil)
        session.stop() // Dismissal after the handoff is safe and idempotent.
    }

    @MainActor @Test func studioVersionRestoresForTheSameSubtitleRelease() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(directory: root)
        let request = PlaybackRequest(media: MediaItem(id: "studio-movie", providerID: "test", kind: .movie, title: "Studio"), episode: nil)
        let source = SubtitleSource(id: "stable-release", providerID: "test", providerName: "Test", label: "English", languageCode: "en", url: URL(string: "https://example.com/subtitle.srt")!)
        let version = try #require(library.saveSubtitleSyncVersion(subtitle: source, offset: 2.5, for: request))
        library.updateSubtitleSelectionPreference(SubtitleSelectionPreference(baseSubtitleKey: source.syncKey, syncVersionID: version.id), for: request)
        let restored = LibraryStore(directory: root)
        let media = TelegramMedia(chatID: 0, messageID: 0, fileID: nil, name: "movie.mp4", caption: "", date: .now, size: 0, duration: 1800, mimeType: "video/mp4", thumbnailFileID: nil, kind: .video, remoteURL: URL(string: "https://example.com/movie.mp4"))
        let session = TelegramPlayerSession(media: media, store: TelegramStore(transport: TelegramFixtureTransport()), queue: [], catalogRequest: request, library: restored)
        let cues = [SubtitleCue(startTime: 10, endTime: 12, text: "Caption")]
        session.setExternalSubtitles(cues, name: source.label, source: source)
        #expect(session.subtitleDelay == 2.5)
        #expect(CaptionTimeline.text(at: 12.6 - session.subtitleDelay, cues: session.externalCues) == "Caption")
        #expect(restored.subtitleVisibilityPreference(for: request) == true)
    }

    @MainActor @Test func catalogPreferencesAreSharedWithWebPlayer() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(directory: root)
        let request = PlaybackRequest(media: MediaItem(id: "parity-movie", providerID: "test", kind: .movie, title: "Parity"), episode: nil)
        let media = TelegramMedia(chatID: 0, messageID: 0, fileID: nil, name: "movie.mp4", caption: "", date: .now, size: 0, duration: 1800, mimeType: "video/mp4", thumbnailFileID: nil, kind: .video, remoteURL: URL(string: "https://example.com/movie.mp4"))
        let session = TelegramPlayerSession(media: media, store: TelegramStore(transport: TelegramFixtureTransport()), queue: [], catalogRequest: request, library: library)
        session.setRate(1.5)
        session.fitToFill = true
        session.selectSubtitle(nil)
        #expect(library.playbackRate(for: request, defaultRate: 1) == 1.5)
        #expect(library.isPlayerZoomedToFill(for: request))
        #expect(library.subtitleVisibilityPreference(for: request) == false)
    }
}
