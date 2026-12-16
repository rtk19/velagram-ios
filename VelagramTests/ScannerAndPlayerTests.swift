import Foundation
import Testing
@testable import Velagram

private actor ScannerSourceResolutionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

struct ScannerAndPlayerTests {
    @Test @MainActor func scannerBatchRestoresCachedSourcesWithoutRewritingUnchangedMetadata() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "partial.mp4")
        try Data(repeating: 0, count: 16).write(to: path)
        let store = TelegramStore(transport: TelegramFixtureTransport())
        let media = [item("Film.1080p.mp4", size: 100, id: 1), item("Film.720p.mp4", size: 200, id: 2)]
        for value in media {
            let json = TelegramJSON.request("file", ["id": .integer(Int64(value.fileID!)), "size": .integer(value.size), "local": .object(["path": .string(path.path), "downloaded_size": .integer(16), "downloaded_prefix_size": .integer(16), "is_downloading_completed": .bool(false)])])
            store.files[value.fileID!] = try #require(TelegramFile(json))
        }
        let request = himym.request
        let downloads = TelegramDownloads(directory: directory)
        downloads.trackCachedSources(media, request: request, store: store)
        let metadata = directory.appending(path: "metadata.json")
        let changed = try metadata.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        downloads.trackCachedSources(media, request: request, store: store)
        #expect(try metadata.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == changed)
        let restored = TelegramDownloads(directory: directory)
        #expect(Set(restored.knownTelegram(for: request, store: store).map(\.id)) == Set(media.map(\.id)))
        #expect(restored.partialFiles.count == 2)
    }

    @Test func releaseMatchingRetainsAliasesAndDistinctEncodes() {
        let film = item("Guardians.of.the.Galaxy.Vol.3.1080p.mp4", size: 2_071_021_127, id: 1)
        let copy = item("Guardians of the Galaxy Vol 3 1080p.mp4", size: film.size, id: 2)
        #expect(OfflineLibraryIndex.sameRelease(film, copy))
        #expect(!OfflineLibraryIndex.sameRelease(film, item(film.name, size: film.size + 1, id: 3)))
        #expect(!OfflineLibraryIndex.sameRelease(item("video.mp4", id: 4), item("video.mp4", id: 5)))
        var original = film, alias = item("renamed.mp4", size: 0, id: 6)
        original.remoteUniqueID = "same-telegram-file"; alias.remoteUniqueID = original.remoteUniqueID
        #expect(OfflineLibraryIndex.sameRelease(original, alias))
        #expect(!OfflineLibraryIndex.sameRelease(item("unknown.mp4", size: 0, id: 7), item("unknown.mp4", size: 0, id: 8)))
    }

    @Test @MainActor func scannerOwnsOneStablePlayerAndDismissalStopsIt() throws {
        let scanner = TitleSourcesSession()
        let request = himym.request
        scanner.activate(request)
        let store = TelegramStore(transport: TelegramFixtureTransport())
        scanner.presentTelegram(item("HIMYM.S06E14.mkv"), request: request, nextRequest: nil, store: store)
        let presentation = try #require(scanner.playback)
        guard case .telegram(let first) = presentation.content else { Issue.record("Expected Telegram player"); return }
        scanner.model(for: request).telegram = [item("another.mkv")]
        scanner.seed([request]); scanner.activate(request)
        #expect(scanner.playback === presentation)
        scanner.presentTelegram(item("replacement.mkv"), request: request, nextRequest: nil, store: store)
        #expect(scanner.playback !== presentation)
        #expect(first.lifecycle == .stopping || first.lifecycle == .stopped)
        let replacement = try #require(scanner.playback)
        scanner.dismissPlayback()
        #expect(scanner.playback == nil)
        guard case .telegram(let second) = replacement.content else { Issue.record("Expected Telegram player"); return }
        #expect(second.lifecycle == .stopping || second.lifecycle == .stopped)
        scanner.dismissPlayback()
    }

    @Test @MainActor func lateSourceResolutionCannotReplaceSelectedTelegramPlayer() async throws {
        let scanner = TitleSourcesSession(), model = TitleSourcesModel()
        let request = himym.request
        scanner.activate(request)
        let gate = ScannerSourceResolutionGate()
        let candidate = PlaybackCandidate(id: "late", preference: .init(providerID: "iptv", serverName: "VOD", audioLanguage: "en"), providerName: "IPTV", subtitleKind: .selectable, resolve: {
            await gate.wait()
            return PlaybackSource(url: URL(string: "https://example.com/movie.mp4")!, headers: [:], subtitles: [], preferredPeakBitRate: nil)
        })
        let opening = Task { await scanner.open(candidate, request: request, nextRequest: nil, model: model) }
        for _ in 0..<100 where model.openingID == nil { await Task.yield() }
        #expect(model.openingID == "late")
        scanner.presentTelegram(item("selected.mkv"), request: request, nextRequest: nil, store: TelegramStore(transport: TelegramFixtureTransport()))
        let selected = scanner.playback
        await gate.release(); await opening.value
        #expect(scanner.playback === selected)
        scanner.dismissPlayback()
    }
    @Test @MainActor func fastSourcePublishesWhileTelegramIsStillStarting() async throws {
        let transport = ScannerStartupGate()
        let store = TelegramStore(transport: transport)
        let model = TitleSourcesModel()
        let context = PlaybackLookupContext(request: PlaybackDiscoveryTests.request)
        let scan = Task { await model.scan(context: context, providers: [ScannerFastProvider()], store: store, pages: 2) }
        // Telegram remains suspended until the assertions have inspected the UI model.
        for _ in 0..<100 where !model.web.contains(where: { $0.id == "scanner-fast" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.web.contains { $0.id == "scanner-fast" })
        #expect(model.searching)
        #expect(model.statuses["scanner-fast"] == "1 sources")
        scan.cancel()
        await transport.release()
        await scan.value
        #expect(!model.searching)
    }

    @Test @MainActor func scannerKeepsModelsAndScanResultsOnlyWithinTheCurrentVisit() async {
        let first = himym.request
        let second = PlaybackRequest(media: first.media, episode: MediaEpisode(id: "s6e15", providerID: "tmdb", showID: "1100", seasonNumber: 6, number: 15, title: nil, overview: nil, posterURL: nil))
        let session = TitleSourcesSession()
        session.seed([second, first]); session.activate(first)
        let original = session.model(for: first)
        original.telegram = [item("HIMYM.S06E14.mkv")]
        original.searching = false
        _ = session.model(for: second)
        #expect(session.model(for: first) === original)
        #expect(session.model(for: first).telegram.count == 1)
        #expect(session.adjacent(to: first, offset: 1)?.contentID == second.contentID)
        #expect(session.adjacent(to: second, offset: -1)?.contentID == first.contentID)
        #expect(session.adjacent(to: first, offset: -1) == nil)
        #expect(TitleSourcesSession().model(for: first).telegram.isEmpty)
        var searches = 0
        await confirmation("An episode is scanned once per revision") { started in
            session.scan(request: first, revision: "initial") { searches += 1; started() }
            session.scan(request: first, revision: "initial") { searches += 1; started() }
            for _ in 0..<100 where searches == 0 { await Task.yield() }
        }
        #expect(searches == 1)
    }
    @Test func portraitLevelGesturesUseVideoHeightForTheirScale() {
        let frame = PlayerGestureRegion.frame(viewport: CGSize(width: 400, height: 880), video: CGSize(width: 1920, height: 1080))
        #expect(frame == CGRect(x: 0, y: 327.5, width: 400, height: 225))
        #expect(!frame.contains(CGPoint(x: 80, y: 200)))
        #expect(frame.contains(CGPoint(x: 80, y: 400)))
        #expect(PlayerGestureRegion.delta(translation: -67.5, height: frame.height) == 0.5)
        #expect(PlayerGestureRegion.frame(viewport: CGSize(width: 880, height: 400), video: CGSize(width: 1920, height: 1080)) == CGRect(x: 0, y: 0, width: 880, height: 400))
    }

    @Test @MainActor func onlyTheVisibleEpisodeRunsAndManualPauseSurvivesPaging() async throws {
        let first = himym.request
        let second = PlaybackRequest(media: first.media, episode: .manual(show: first.media, season: 6, episode: 15))
        let session = TitleSourcesSession(); session.seed([first, second]); session.activate(first)
        let a = session.model(for: first), b = session.model(for: second)
        #expect(!a.pauseGate.paused && b.pauseGate.paused)
        session.activate(second)
        #expect(a.pauseGate.paused && !b.pauseGate.paused)
        var resumed = false
        let waiting = Task { try await a.pauseGate.wait(); resumed = true }
        await Task.yield(); #expect(!resumed)
        session.togglePause(second); #expect(b.manuallyPaused && b.pauseGate.paused)
        session.activate(first)
        try await waiting.value; #expect(resumed)
        session.activate(second); #expect(b.pauseGate.paused)
        session.togglePause(second); #expect(!b.pauseGate.paused)
        let cancelled = Task { try await a.pauseGate.wait() }
        cancelled.cancel()
        do { try await cancelled.value; Issue.record("Paused work must cancel") } catch is CancellationError {}
    }

    @Test @MainActor func pausedTelegramScannerIssuesNoRequestsUntilResumed() async throws {
        let transport = TelegramFixtureTransport()
        let gate = ScannerPauseGate(); gate.paused = true
        let scan = Task { try await TelegramCatalogSearch(transport: transport).search(context: himym, pages: 2, checkpoint: { try await gate.wait() }) { _ in } }
        for _ in 0..<20 { await Task.yield() }
        #expect(await transport.calls().isEmpty)
        gate.paused = false
        try await scan.value
        #expect(!(await transport.calls()).isEmpty)
    }

    @Test @MainActor func scannerMetadataCacheAvoidsRepeatedParsingAndRefreshesChangedSources() {
        let model = TitleSourcesModel()
        let media = (0..<300).map { item("Perf.Show.S01E01.1080p.WEB-DL.HEVC.\($0).mkv", id: Int64($0 + 1)) }
        let coldStart = Date.timeIntervalSinceReferenceDate
        for value in media { _ = model.sourceInfo(value, origin: "Fixture") }
        let cold = Date.timeIntervalSinceReferenceDate - coldStart
        let warmStart = Date.timeIntervalSinceReferenceDate
        for value in media { _ = model.sourceInfo(value, origin: "Fixture") }
        let warm = Date.timeIntervalSinceReferenceDate - warmStart
        print("Scanner metadata, 300 results: cold=\(cold * 1000)ms, cached=\(warm * 1000)ms")
        let changed = item("Perf.Show.S01E01.720p.mp4", size: 42, id: 1)
        let info = model.sourceInfo(changed, origin: "Renamed chat")
        #expect(info.origin == "Renamed chat")
        #expect(info.metadata?.sizeBytes == 42)
        #expect(info.metadata?.container == "MP4" || info.metadata?.container == "mp4")
        #expect(model.sourceInfo(media[0], origin: "Fixture").title == media[0].name)
    }
    @Test @MainActor func scannerOnlyRendersTheCurrentAndAdjacentEpisodesInALargeSeason() {
        let request = himym.request
        let episodes = (1...1000).map { PlaybackRequest(media: request.media, episode: .manual(show: request.media, season: 1, episode: $0)) }
        #expect(TitleSourcesView.visibleEpisodeIDs(in: episodes, active: episodes[499].contentID) == Set(episodes[498...500].map(\.contentID)))
        #expect(TitleSourcesView.visibleEpisodeIDs(in: episodes, active: episodes[0].contentID).count == 2)
        #expect(TitleSourcesView.visibleEpisodeIDs(in: episodes, active: episodes[999].contentID).count == 2)
    }

    private func item(_ name: String, size: Int64 = 88_200_000, id: Int64 = 1, caption: String = "") -> TelegramMedia {
        TelegramMedia(chatID: id, messageID: id, fileID: Int(id), name: name, caption: caption, date: Date(timeIntervalSince1970: Double(id)), size: size,
            duration: 1200, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)
    }
    private var himym: PlaybackLookupContext {
        let media = MediaItem(id: "1100", providerID: "tmdb", kind: .series, title: "How I Met Your Mother", originalTitle: "How I Met Your Mother", tmdbID: 1100)
        let ep = MediaEpisode(id: "s6e14", providerID: "tmdb", showID: "1100", seasonNumber: 6, number: 14, title: nil, overview: nil, posterURL: nil)
        var context = PlaybackLookupContext(request: PlaybackRequest(media: media, episode: ep)); context.alternativeTitles = ["איך פגשתי את אמא"]
        return context
    }
    @Test(arguments: ["How.I.Met.Your.Mother.S06E14.mkv", "HIMYM.s6e14.720p.mkv", "H.I.M.Y.M.S06E14.Web-DL.mkv", "איך פגשתי את אמא עונה 6 פרק 14.mkv", "איך_פגשתי_את_אמא_ע6פ14_720p.mkv", "איך פגשתי את אמא, עונה 6, פרק 14ת.mkv", "How I Met Your Mother season 6 episode 14.mkv", "HIMYM S 6 , E 14.mkv", "HIMYM 6x14.mkv"])
    func findsRequestedEpisodeAcrossLanguagesAndFormats(_ name: String) {
        #expect(TelegramCatalogMatching.score(item(name), context: himym) != nil)
    }
    @Test func neverMixesSeasonsOrEpisodesWhenUsingAbbreviations() {
        #expect(TelegramCatalogMatching.score(item("HIMYM.S05E14.mkv"), context: himym) == nil)
        #expect(TelegramCatalogMatching.score(item("HIMYM.S06E15.mkv"), context: himym) == nil)
        #expect(TelegramCatalogMatching.score(item("Another.Show.S06E14.mkv"), context: himym) == nil)
        #expect(TelegramCatalogMatching.score(item("פרק 14.mkv"), context: himym, chatTitle: "איך פגשתי את אמא עונה 6") != nil)
        #expect(TelegramCatalogMatching.score(item("פרק 14.mkv"), context: himym, chatTitle: "איך פגשתי את אמא עונה 5") == nil)
    }
    @Test func preferredLanguageIsSearchedFirstWithoutDroppingOtherLanguage() {
        let hebrew = TelegramCatalogMatching.queries(himym, language: .hebrew)
        let english = TelegramCatalogMatching.queries(himym, language: .english)
        #expect(hebrew.first?.contains("איך פגשתי") == true)
        #expect(english.first?.contains("how i met") == true)
        #expect(Set(hebrew) == Set(english))
    }
    @Test func scanProgressCompletesAllScheduledOptions() async throws {
        let recorder = ScanProgressRecorder()
        try await TelegramCatalogSearch(transport: TelegramFixtureTransport()).search(context: himym, pages: 2, onProgress: { await recorder.append($0) }) { _ in }
        let values = await recorder.values
        let last = try #require(values.last)
        #expect(last.completed > 0)
        #expect(last.completed == last.total)
        #expect(values.allSatisfy { $0.completed <= $0.total })
        #expect(values.contains { $0.task.contains("Searching:") })
    }
    @Test func queryPlanIncludesAcronymsHebrewAndSeasonFormats() {
        let queries = TelegramCatalogMatching.queries(himym)
        #expect(queries.contains { $0 == "himym S06E14" })
        #expect(queries.contains { $0 == "h.i.m.y.m S6E14" })
        #expect(queries.contains { $0.contains("איך פגשתי את אמא") && $0.contains("ע6פ14") })
        #expect(queries.contains { $0.contains("season 6 episode 14") })
        #expect(Set(queries).count == queries.count)
    }
    @Test func identicalReleasesCollapseButKeepEveryLocationAndDifferentEncodes() {
        let media = [item("H.I.M.Y.M.S06E14.720p.mkv", id: 1), item("h_i_m_y_m_s06e14_720p.mkv", id: 2), item("H.I.M.Y.M.S06E14.720p.mkv", size: 150_000_000, id: 3), item("HIMYM.S06E14.1080p.mkv", id: 4)]
        let groups = TelegramReleaseGroup.group(media)
        #expect(groups.count == 3)
        #expect(groups.first { $0.locations.count == 2 }?.representative.messageID == 2)
        #expect(groups.flatMap(\.locations).count == 4)
        #expect(TelegramReleaseGroup.group([item("video.mp4", id: 1), item("video.mp4", id: 2)]).count == 2)
    }
    @Test func remoteFileIdentityGroupsRenamedCopies() {
        var first = item("Release.mkv"); first.remoteUniqueID = "same-file"
        var second = item("Renamed.Release.mkv", id: 2); second.remoteUniqueID = "same-file"
        #expect(TelegramReleaseGroup.group([first, second]).count == 1)
    }
    @Test func sourceSortsAndTextFilteringKeepUnknownValuesLast() {
        let high = SourceResultInfo(id: "high", title: "Release", origin: "Hebrew series", metadata: .init(origin: "Telegram", quality: "1080p", sizeBytes: 300, container: "MKV", audioLanguage: nil, releaseType: nil), date: Date(timeIntervalSince1970: 100))
        let low = SourceResultInfo(id: "low", title: "Release", origin: "Other", metadata: .init(origin: "Telegram", quality: "720p", sizeBytes: 100, container: "MP4", audioLanguage: nil, releaseType: nil), date: Date(timeIntervalSince1970: 200))
        let unknown = SourceResultInfo(id: "unknown", title: "Release", origin: "Web", metadata: nil, date: nil)
        for ascending in [true, false] {
            #expect([unknown, low, high].sorted { SourceResultInfo.ordered($0, $1, by: .size, ascending: ascending) }.last?.id == "unknown")
        }
        #expect(SourceResultInfo.ordered(high, low, by: .quality, ascending: false))
        #expect(SourceResultInfo.ordered(low, high, by: .date, ascending: false))
        #expect(high.matches("hebrew mkv 1080")); #expect(!low.matches("hebrew"))
    }
    @Test func exclusionAndFileTypeFiltersCombineWithPositiveSearch() {
        let release = SourceResultInfo(id: "raw", title: "WWE Raw 22.9.2000.mkv", origin: "Archive",
                                       metadata: .init(origin: "Telegram", quality: "1080p", sizeBytes: 300, container: "MKV",
                                                       audioLanguage: nil, releaseType: nil), date: nil, additionalText: "Hebrew subtitles")
        #expect(release.matches("wwe raw", fileType: "MKV"))
        #expect(!release.matches("wwe raw", excluding: "2000"))
        #expect(!release.matches("wwe", excluding: "cam, 2000"))
        #expect(!release.matches("wwe", excluding: "HEBREW"))
        #expect(!release.matches("wwe", fileType: "MP4"))
        #expect(release.matches("wwe", excluding: "2001 CAM", fileType: "MKV"))
        #expect(!release.matches("smackdown", excluding: "2001", fileType: "MKV"))
        let unknown = SourceResultInfo(id: "unknown", title: "Stream", origin: "Web", metadata: nil, date: nil)
        #expect(unknown.matches("", fileType: "All"))
        #expect(!unknown.matches("", fileType: "MKV"))
    }
    @Test func fileFormatBadgesNormalizeFormatsAndKeepStableColors() {
        #expect(SourceFileFormat.name(title: "release.mp4", container: "MKV") == "MP4")
        #expect(SourceFileFormat.name(title: "release", container: "x-matroska") == "MKV")
        #expect(SourceFileFormat.name(title: "release", container: nil) == nil)
        #expect(SourceFileFormat.hue("mp4") == SourceFileFormat.hue("MP4"))
        #expect(SourceFileFormat.hue("MKV") != SourceFileFormat.hue("MP4"))
        #expect(SourceFileFormat.hue("AVI") != SourceFileFormat.hue("MP4"))
        #expect(SourceFileFormat.hue("CUSTOM") == SourceFileFormat.hue("custom"))
    }
    @Test func introCountdownFillsPausesAndFiresOnlyOnce() {
        let intro = PlaybackSkipSegment(kind: .intro, start: 10, end: 30, source: .introDB, confidence: nil)
        var countdown = IntroSkipCountdown()
        let advanceResult1 = !countdown.advance(segment: intro, mode: .threeSeconds, position: 10, playing: true, uptime: 0)
        #expect(advanceResult1)
        let advanceResult2 = !countdown.advance(segment: intro, mode: .threeSeconds, position: 11, playing: true, uptime: 1)
        #expect(advanceResult2)
        #expect(abs(countdown.progress - 1.0 / 3) < 0.001)
        let advanceResult3 = !countdown.advance(segment: intro, mode: .threeSeconds, position: 11, playing: false, uptime: 2)
        #expect(advanceResult3)
        let advanceResult4 = !countdown.advance(segment: intro, mode: .threeSeconds, position: 11, playing: true, uptime: 100)
        #expect(advanceResult4)
        #expect(abs(countdown.progress - 1.0 / 3) < 0.001)
        let advanceResult5 = !countdown.advance(segment: intro, mode: .threeSeconds, position: 12, playing: true, uptime: 101)
        #expect(advanceResult5)
        let advanceResult6 = countdown.advance(segment: intro, mode: .threeSeconds, position: 13, playing: true, uptime: 102)
        #expect(advanceResult6)
        #expect(countdown.progress == 1)
        let advanceResult7 = !countdown.advance(segment: intro, mode: .threeSeconds, position: 14, playing: true, uptime: 103)
        #expect(advanceResult7)
    }
    @Test func automaticIntroSkipRespectsOffShortIntrosAndOtherSegments() {
        let short = PlaybackSkipSegment(kind: .intro, start: 10, end: 14, source: .introDB, confidence: nil)
        for mode in [AutoIntroSkip.off, .fiveSeconds] {
            var countdown = IntroSkipCountdown()
            let advanceResult8 = !countdown.advance(segment: short, mode: mode, position: 10, playing: true, uptime: 0)
            #expect(advanceResult8)
            let advanceResult9 = !countdown.advance(segment: short, mode: mode, position: 11, playing: true, uptime: 100)
            #expect(advanceResult9)
            #expect(countdown.progress == 0)
        }
        var immediate = IntroSkipCountdown()
        let advanceResult10 = immediate.advance(segment: short, mode: .immediate, position: 10, playing: true, uptime: 0)
        #expect(advanceResult10)
        for kind in [PlaybackSkipSegmentKind.outro, .recap, .preview] {
            var countdown = IntroSkipCountdown()
            let segment = PlaybackSkipSegment(kind: kind, start: 10, end: 30, source: .introDB, confidence: nil)
            let advanceResult11 = !countdown.advance(segment: segment, mode: .immediate, position: 10, playing: true, uptime: 0)
            #expect(advanceResult11)
        }
        var late = IntroSkipCountdown()
        let advanceResult12 = !late.advance(segment: short, mode: .threeSeconds, position: 13, playing: true, uptime: 0)
        #expect(advanceResult12)
        let advanceResult13 = !late.advance(segment: short, mode: .threeSeconds, position: 13, playing: true, uptime: 100)
        #expect(advanceResult13)
    }
    @Test func actionPromptsOnlyHideAfterManualControlsDismissal() {
        var visibility = PlaybackActionVisibility()
        #expect(!visibility.hidden)
        visibility.manualTap(controlsWereVisible: false)
        #expect(!visibility.hidden)
        visibility.manualTap(controlsWereVisible: true)
        #expect(visibility.hidden)
        visibility.newAction()
        #expect(!visibility.hidden)
    }
    @Test func stoppedTelegramDownloadsRetryWithBackoffWithoutInfiniteRestarts() {
        var retry = TelegramDownloadRetry()
        let first = retry.delay(downloadedBytes: 100)
        let second = retry.delay(downloadedBytes: 100)
        let third = retry.delay(downloadedBytes: 100)
        let exhausted = retry.delay(downloadedBytes: 100)
        let progressed = retry.delay(downloadedBytes: 200)
        #expect(first == 0.5 && second == 1 && third == 2)
        #expect(exhausted == nil)
        #expect(progressed == 0.5)
    }
    @Test func downloadActivityAggregatesBytesAndDoesNotInventUnknownProgress() throws {
        let first = DownloadActivityItem(id: "first", title: "First", detail: "Movie", received: 100, total: 100, fraction: 1, artwork: nil)
        let second = DownloadActivityItem(id: "second", title: "Second", detail: "Episode", received: 0, total: 900, fraction: 0, artwork: nil)
        #expect(DownloadActivityAttributes.progress([first, second]) == 0.1)
        var unknown = second; unknown.fraction = nil; unknown.total = 0
        #expect(DownloadActivityAttributes.progress([first, unknown]) == nil)
        #expect(DownloadActivityAssets.url("../outside.jpg") == nil)
        #expect(DownloadActivityAssets.itemID("web:private-source") == DownloadActivityAssets.itemID("web:private-source"))
        #expect(!DownloadActivityAssets.itemID("web:private-source").contains("private"))
        let state = DownloadActivityAttributes.ContentState(items: [first, second], activeCount: 2, completedCount: 0, fraction: 0.1,
                                                          speed: "2 MB/s", status: "Downloading", red: 0.2, green: 0.5, blue: 1)
        #expect(try JSONEncoder().encode(state).count < 4096)
    }
    @MainActor @Test func downloadActivitySnapshotIncludesEpisodeIdentity() {
        let downloads = TelegramDownloads()
        let show = MediaItem(id: "show", providerID: "tmdb", kind: .series, title: "My Show")
        let episode = MediaEpisode(id: "episode", providerID: "tmdb", showID: "show", seasonNumber: 2, number: 3,
                                   title: "Episode title", overview: nil, posterURL: nil)
        downloads.webRequests["episode"] = PlaybackRequest(media: show, episode: episode)
        downloads.webTitles["episode"] = "Server release"
        downloads.webActive = ["episode"]
        downloads.transferProgress["web:episode"] = DownloadTransferProgress(received: 50, total: 100, bytesPerSecond: 20, sampledAt: 0)
        let item = downloads.activityRecords().first?.item
        #expect(item?.title == "My Show")
        #expect(item?.detail == "Season 2 · Episode 3")
        #expect(item?.fraction == 0.5)
    }
    @Test func subtitleClockHandlesPauseSeeksDelayAndOverlappingDialogue() throws {
        let cues = [SubtitleCue(startTime: 1, endTime: 3, text: "Hello"), SubtitleCue(startTime: 2, endTime: 4, text: "שלום")]
        #expect(CaptionTimeline.text(at: 0, cues: cues) == "")
        #expect(CaptionTimeline.text(at: 2.5, cues: cues) == "Hello\nשלום")
        #expect(CaptionTimeline.text(at: 4, cues: cues) == "")
        let delayed = try SubtitleParser.cues(from: CaptionTimeline.webVTT(cues, delay: 1.5))
        #expect(delayed.first?.startTime == 2.5)
        #expect(TelegramPlayerSession.prefersNative(item("Release.mp4")))
        #expect(!TelegramPlayerSession.prefersNative(item("Release.mkv")))
    }
}

private actor ScanProgressRecorder {
    var values: [TelegramScanProgress] = []
    func append(_ value: TelegramScanProgress) { values.append(value) }
}

struct PlaybackDiagnosticsTests {
    @Test func speedExcludesCachedBaselineAndExpiresWhenUpdatesStop() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let diagnostics = PlaybackDiagnostics(total: 1000, directory: directory)
        func file(_ bytes: Int64) throws -> TelegramFile {
            try #require(TelegramFile(.request("file", ["id": .integer(1), "size": .integer(1000), "local": .object(["downloaded_size": .integer(bytes), "is_downloading_active": .bool(true), "download_offset": .integer(512), "downloaded_prefix_size": .integer(128)])])))
        }
        diagnostics.sample(try file(100), now: 10)
        #expect(diagnostics.snapshot(now: 10).bytesPerSecond == 0)
        diagnostics.sample(try file(300), now: 12)
        #expect(diagnostics.snapshot(now: 12).bytesPerSecond == 100)
        #expect(diagnostics.snapshot(now: 16).bytesPerSecond == 0)
        let read = diagnostics.beginRead(512, count: 64)
        #expect(diagnostics.snapshot().waitingReads == 1)
        diagnostics.endRead(read)
        #expect(diagnostics.snapshot().waitingReads == 0)
        diagnostics.delivered(64)
        #expect(diagnostics.snapshot().delivered == 64)
        diagnostics.flush()
        let record = try #require(String(contentsOf: diagnostics.url, encoding: .utf8).split(separator: "\n").first)
        let json = try #require(JSONSerialization.jsonObject(with: Data(record.utf8)) as? [String: Any])
        #expect(Set(json.keys) == Set(["session", "time", "event", "metrics"]))
    }
}

private struct ScannerFastProvider: PlaybackProvider {
    let id = "scanner-fast"
    func candidates(for context: PlaybackLookupContext) async throws -> [PlaybackCandidate] {
        [PlaybackDiscoveryTests.candidate(id)]
    }
}

private actor ScannerStartupGate: TelegramTransport {
    nonisolated let updates: AsyncStream<TelegramJSON> = AsyncStream { $0.finish() }
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func request(_ query: TelegramJSON, timeout: TimeInterval) async throws -> TelegramJSON {
        if !released { await withCheckedContinuation { continuation = $0 } }
        try Task.checkCancellation()
        return .request("authorizationStateWaitPhoneNumber")
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}


@Suite("Source playback history")
struct SourcePlaybackHistoryTests {
    @Test @MainActor func historyPersistsAndKeepsEveryPlayedSourceWithoutDuplicates() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(directory: directory)
        let request = PlaybackDiscoveryTests.request
        library.recordPlayedSource("web:first", for: request)
        library.recordPlayedSource("telegram:release", for: request)
        library.recordPlayedSource("web:first", for: request)
        library.recordPlayedSource("web:first", for: request)
        #expect(library.sourceHistory(for: request) == ["web:first", "telegram:release"])
        await library.flushPlaybackProgress()
        #expect(LibraryStore(directory: directory).sourceHistory(for: request) == ["web:first", "telegram:release"])
    }

    @Test @MainActor func historyIsScopedToAnEpisodeAndSurvivesProviderIdentityChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(directory: directory)
        func request(provider: String, episode: Int) -> PlaybackRequest {
            let media = MediaItem(id: provider, providerID: provider, kind: .series, title: "Show", tmdbID: 42)
            let episode = MediaEpisode(id: "\(provider)-\(episode)", providerID: provider, showID: media.id,
                seasonNumber: 1, number: episode, title: nil, overview: nil, posterURL: nil)
            return PlaybackRequest(media: media, episode: episode)
        }
        library.recordPlayedSource("web:one", for: request(provider: "tmdb", episode: 1))
        library.recordPlayedSource("telegram:two", for: request(provider: "tmdb", episode: 2))
        #expect(library.sourceHistory(for: request(provider: "server", episode: 1)) == ["web:one"])
        #expect(library.sourceHistory(for: request(provider: "server", episode: 2)) == ["telegram:two"])
        #expect(library.sourceHistory(for: request(provider: "server", episode: 3)).isEmpty)
    }

    @Test func adaptiveDownloadProgressDoesNotInventByteCounts() {
        let progress = DownloadTransferProgress(received: 0, total: 0, bytesPerSecond: 0, sampledAt: 0, mediaFraction: 0.42)
        #expect(progress.fraction == 0.42)
        #expect(progress.percentage == "42%")
        #expect(!progress.sizeLabel.contains("0 bytes"))
        #expect(progress.speedLabel(now: 10) == "Video download")
    }

    @Test func legacyDownloadsRemainDecodableAndAdaptivePackagesUseNativePlayback() throws {
        let media = TelegramMedia(chatID: 0, messageID: 42, fileID: nil, name: "Offline.movpkg", caption: "", date: .now,
            size: 100, duration: 10, mimeType: "application/vnd.apple.mpegurl", thumbnailFileID: nil, kind: .video, remoteURL: nil)
        let legacy = TelegramSavedDownload(media: media, filename: "video.mp4", savedAt: .now)
        let decoded = try JSONDecoder().decode(TelegramSavedDownload.self, from: JSONEncoder().encode(legacy))
        #expect(decoded.offlineAssetPath == nil)
        #expect(decoded.url.lastPathComponent == "video.mp4")
        var package = legacy
        package.offlineAssetPath = "Library/test.movpkg"
        #expect(package.url.path == NSHomeDirectory() + "/Library/test.movpkg")
        #expect(!package.isCached)
        #expect(TelegramPlayerSession.prefersNative(media))
    }
}


@Suite(.serialized)
struct OfflineSourceDownloadIntegrationTests {
    // Serve a short MP4 and HLS VOD from MYKO_DOWNLOAD_FIXTURE_URL to exercise
    // the real download stack without provider credentials or third-party media.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MYKO_DOWNLOAD_FIXTURE_URL"] != nil),
          arguments: ["video.mp4", "video.m3u8"])
    @MainActor func downloadsAndReopensOffline(_ path: String) async throws {
        let base = try #require(ProcessInfo.processInfo.environment["MYKO_DOWNLOAD_FIXTURE_URL"])
        let url = try #require(URL(string: base + "/" + path))
        let id = "offline-integration-" + UUID().uuidString
        let media = MediaItem(id: id, providerID: "test", kind: .movie, title: "Offline integration")
        let request = PlaybackRequest(media: media, episode: nil)
        let source = PlaybackSource(url: url, headers: [:], subtitles: [], preferredPeakBitRate: nil)
        let candidate = PlaybackCandidate(id: id, preference: .init(providerID: "test", serverName: path, audioLanguage: "en"),
            providerName: "Local fixture", subtitleKind: .selectable, resolve: { source })
        let downloads = TelegramDownloads.shared
        downloads.begin(candidate, request: request)
        defer { downloads.cancelWeb(id) }
        for _ in 0..<300 where downloads.webActive.contains(id) {
            try await Task.sleep(for: .milliseconds(200))
        }
        #expect(!downloads.webActive.contains(id), "Download did not finish before timeout")
        #expect(downloads.webErrors[id] == nil, "\(downloads.webErrors[id] ?? "")")
        let record = try #require(downloads.available(for: request).first { $0.sourceID == id })
        defer { try? downloads.remove(record) }
        #expect(FileManager.default.fileExists(atPath: record.url.path))
        #expect(downloads.local(record.media) == record.url)
        #expect(record.media.size > 0)
        #expect(record.offlineAssetPath != nil || path.hasSuffix(".mp4"))
    }
}
