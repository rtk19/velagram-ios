import Foundation
import Testing
@testable import Velagram

private actor CatalogBatches {
    var items: [TelegramMedia] = []
    func set(_ value: [TelegramMedia]) { items = value }
}
private struct CatalogFixtureProvider: PlaybackProvider {
    let id: String
    let fails: Bool
    func candidates(for context: PlaybackLookupContext) async throws -> [PlaybackCandidate] {
        if fails { throw AppError.noStream }
        return [PlaybackDiscoveryTests.candidate(id)]
    }
}
struct TelegramCatalogSearchTests {
    func context(title: String = "Example Show", year: String = "2025-01-01", episode: Int? = 2) -> PlaybackLookupContext {
        let item = MediaItem(id: "123", providerID: "tmdb", kind: episode == nil ? .movie : .series, title: title, releaseDate: year)
        let ep = episode.map { MediaEpisode(id: "123:1:\($0)", providerID: "tmdb", showID: "123", seasonNumber: 1, number: $0, title: nil, overview: nil, posterURL: nil) }
        return PlaybackLookupContext(request: PlaybackRequest(media: item, episode: ep))
    }
    func media(_ name: String, caption: String = "", id: Int64 = 1) -> TelegramMedia {
        TelegramMedia(chatID: 7, messageID: id, fileID: Int(id), name: name, caption: caption, date: .now,
                      size: 2_000_000_000, duration: 3600, mimeType: "video/x-matroska", thumbnailFileID: nil, kind: .video, remoteURL: nil)
    }
    @Test func exactEpisodeAndAliasesRejectAdjacentEpisodesAndSeasons() {
        var request = context(); request.alternativeTitles = ["סדרה לדוגמה"]
        #expect(TelegramCatalogMatching.score(media("Example_Show_S01E02_1080p.mkv"), context: request) != nil)
        #expect(TelegramCatalogMatching.score(media("סדרה לדוגמה עונה 1 פרק 2.mkv"), context: request) != nil)
        #expect(TelegramCatalogMatching.score(media("Example.Show.1x02.mkv"), context: request) != nil)
        #expect(TelegramCatalogMatching.score(media("Example.Show.S01E03.mkv"), context: request) == nil)
        #expect(TelegramCatalogMatching.score(media("Example.Show.S02E02.mkv"), context: request) == nil)
        #expect(TelegramCatalogMatching.score(media("Another.Show.S01E02.mkv"), context: request) == nil)
    }
    @Test(arguments: [
        "אדון המסתורין | עונה 1 פרק 2.mkv",
        "אדון המסתורין |עונה 1 פרק 2.mkv",
        "אדון המסתורין | עונה: 01 | פרק: 002.mkv",
        "אדון המסתורין עונה 1 • פרק 2.mkv",
        "אדון המסתורין פרק 2.mkv",
        "אדון המסתורין | פרק: 02.mkv"
    ])
    func hebrewCommunityReleaseVariants(name: String) {
        let request = context(title: "Lord of Mysteries")
        #expect(TelegramCatalogMatching.score(media(name), context: request) != nil)
        #expect(TelegramCatalogMatching.score(media("video.mkv", caption: name), context: request) != nil)
        #expect(TelegramCatalogMatching.queries(request, language: .hebrew).contains("אדון המסתורין פרק 2"))
    }
    @Test(arguments: [
        "אדון המסתורין פרק 20.mkv",
        "אדון המסתורין | עונה 2 | פרק 2.mkv",
        "אדון המסתורין עונה: 2 פרק: 2.mkv",
        "סדרה אחרת פרק 2.mkv"
    ])
    func hebrewReleaseRejectsWrongIdentityOrEpisode(name: String) {
        #expect(TelegramCatalogMatching.score(media(name), context: context(title: "Lord of Mysteries")) == nil)
    }
    func datedContext(_ date: String = "2003-02-24") -> PlaybackLookupContext {
        let item = MediaItem(id: "raw", providerID: "tmdb", kind: .series, title: "WWE Raw")
        let episode = MediaEpisode(id: "raw:11:8", providerID: "tmdb", showID: "raw", seasonNumber: 11,
                                   number: 8, title: nil, overview: nil, posterURL: nil, releaseDate: date)
        return PlaybackLookupContext(request: PlaybackRequest(media: item, episode: episode))
    }
    @Test(arguments: ["WWE Raw 02.24.2003.mkv", "WWF Raw 24/02/2003.mp4", "WWE.Raw.2003-02-24.mkv",
                      "WWE Raw 2.24.2003.mkv", "WWE Raw 02.23.2003.mkv", "WWE Raw 25.02.2003.mkv"])
    func datedReleasesMatchAcrossFormatsAndOneDayBoundary(name: String) {
        #expect(TelegramCatalogMatching.score(media(name), context: datedContext()) != nil)
        #expect(TelegramCatalogMatching.score(media("video.mp4", caption: name), context: datedContext()) != nil)
    }
    @Test func exactAirDateRanksAboveTimezoneFallbackWithoutUsingUploadDate() throws {
        let request = datedContext()
        let exact = try #require(TelegramCatalogMatching.score(media("WWE Raw 02.24.2003.mkv"), context: request))
        let fallback = try #require(TelegramCatalogMatching.score(media("WWE Raw 02.25.2003.mkv"), context: request))
        #expect(exact > fallback)
        for name in ["WWE Raw 02.26.2003.mkv", "WWE Raw 02.24.2000.mkv", "WWE SmackDown 02.24.2003.mkv",
                     "WWE Raw S12E08 02.24.2003.mkv", "WWE Raw 02.30.2003.mkv", "WWE Raw.mkv"] {
            #expect(TelegramCatalogMatching.score(media(name), context: request) == nil)
        }
        let queries = TelegramCatalogMatching.queries(request, language: .english)
        for code in ["02.24.2003", "24.02.2003", "2003-02-24", "02.23.2003", "02.25.2003"] {
            #expect(queries.contains("wwe raw " + code))
        }
    }
    @Test func airDateWindowsHandleCalendarBoundariesAndAmbiguousDateOrders() {
        #expect(TelegramCatalogMatching.score(media("WWE Raw 12.31.2003.mkv"), context: datedContext("2004-01-01")) != nil)
        #expect(TelegramCatalogMatching.score(media("WWE Raw 29.02.2004.mkv"), context: datedContext("2004-03-01")) != nil)
        #expect(TelegramCatalogMatching.score(media("WWE Raw 03.02.2003.mkv"), context: datedContext("2003-03-02")) != nil)
        #expect(TelegramCatalogMatching.score(media("WWE Raw 03.02.2003.mkv"), context: datedContext("2003-02-03")) != nil)
        #expect(TelegramCatalogMatching.civilDate(year: 2003, month: 2, day: 29) == nil)
        #expect(TelegramCatalogMatching.airDate(datedContext("invalid")) == nil)
    }
    @Test func animeSearchesAndMatchesAbsoluteAndRelativeNumbers() {
        let item = MediaItem(id: "naruto", providerID: "tmdb", kind: .series, title: "Naruto")
        let ep = MediaEpisode(id: "naruto:2:11", providerID: "tmdb", showID: "naruto", seasonNumber: 2, number: 11, title: nil, overview: nil, posterURL: nil)
        var request = PlaybackLookupContext(request: PlaybackRequest(media: item, episode: ep))
        request.isAnime = true
        request.absoluteEpisodeNumber = 63
        request.seasonRelativeEpisodeNumber = 11
        let queries = TelegramCatalogMatching.queries(request, language: .english)
        #expect(queries.contains("naruto S02E11"))
        #expect(queries.contains("naruto E63"))
        for name in ["Naruto E63.mkv", "Naruto - 063 [1080p].mkv", "Naruto Episode 63.mkv", "Naruto S02E11.mkv"] {
            #expect(TelegramCatalogMatching.score(media(name), context: request) != nil)
        }
        for name in ["Naruto E64.mkv", "Naruto E163.mkv", "Naruto S02E63.mkv", "Other Anime E63.mkv"] {
            #expect(TelegramCatalogMatching.score(media(name), context: request) == nil)
        }
        request.isAnime = false
        #expect(!TelegramCatalogMatching.queries(request).contains("naruto E63"))
        #expect(TelegramCatalogMatching.score(media("Naruto E63.mkv"), context: request) == nil)
    }
    @Test func animeCatalogContinuousNumberAlsoMatchesRelativeRelease() {
        let item = MediaItem(id: "naruto", providerID: "tmdb", kind: .series, title: "Naruto")
        let ep = MediaEpisode(id: "naruto:2:63", providerID: "tmdb", showID: "naruto", seasonNumber: 2, number: 63, title: nil, overview: nil, posterURL: nil)
        var request = PlaybackLookupContext(request: PlaybackRequest(media: item, episode: ep))
        request.isAnime = true
        request.absoluteEpisodeNumber = 63
        request.seasonRelativeEpisodeNumber = 11
        #expect(TelegramCatalogMatching.queries(request).contains("naruto S02E11"))
        #expect(TelegramCatalogMatching.score(media("Naruto S02E11.mkv"), context: request) != nil)
    }
    @Test func moviesRejectRemakesAndPartialWordTitleMatches() {
        let request = context(title: "It", year: "2017-09-01", episode: nil)
        #expect(TelegramCatalogMatching.score(media("It.2017.1080p.mkv"), context: request) != nil)
        #expect(TelegramCatalogMatching.score(media("It.1990.1080p.mkv"), context: request) == nil)
        #expect(TelegramCatalogMatching.score(media("Titanic.2017.1080p.mkv"), context: request) == nil)
        #expect(TelegramCatalogMatching.score(media("It.S01E02.mkv"), context: request) == nil)
    }
    @Test func releaseMetadataIncludesQualityContainerSizeAndRelease() {
        let metadata = TelegramCatalogMatching.metadata(media("Example_Show_S01E02_1080p_WEB-DL.mkv"))
        #expect(metadata.quality == "1080P")
        #expect(metadata.container == "MKV")
        #expect(metadata.releaseType == "WEB-DL")
        #expect(metadata.sizeBytes == 2_000_000_000)
    }
    @Test func searchUsesCatalogQueryAndRemotePaginationThenDeduplicates() async throws {
        let match = try fixture(#"{"id":1,"chat_id":7,"date":100,"content":{"@type":"messageDocument","caption":{"text":""},"document":{"file_name":"Example.Show.S01E02.1080p.mkv","mime_type":"video/x-matroska","document":{"id":1,"size":100}}}}"#)
        let wrong = try fixture(#"{"id":2,"chat_id":7,"date":100,"content":{"@type":"messageVideo","video":{"file_name":"Example.Show.S01E03.mp4","video":{"id":2,"size":100}}}}"#)
        let transport = TelegramFixtureTransport { query in
            .request("foundMessages", ["messages": .array([match, wrong]), "next_offset": .string(query["offset"].string == "" ? "older" : "")])
        }
        let batches = CatalogBatches()
        try await TelegramCatalogSearch(transport: transport).search(context: context()) { await batches.set($0) }
        #expect(await batches.items.map(\.messageID) == [1])
        let calls = await transport.calls()
        #expect(calls.filter { $0.type == "searchMessages" }.allSatisfy { $0["chat_id"] == .null })
        #expect(calls.contains { $0.type == "searchChats" })
        #expect(calls.contains { $0["offset"].string == "older" })
        #expect(calls.contains { $0["query"].string == "example show S01E02" })
    }
    @Test func largePaginatedSearchKeepsScoreThenDateOrderingAndUniqueMessages() async throws {
        let messages: [TelegramJSON] = (1...300).map { id in
            .object(["id": .integer(Int64(id)), "chat_id": .integer(7), "date": .integer(Int64(id)),
                "content": .request("messageDocument", ["caption": .object(["text": .string("")]),
                    "document": .object(["file_name": .string(id == 1 ? "Example" : "Example.Extended.2025.1080p.\(id).mkv"),
                        "mime_type": .string("video/x-matroska"),
                        "document": .object(["id": .integer(Int64(id)), "size": .integer(100)])])])])
        }
        let transport = TelegramFixtureTransport { query in
            guard query.type == "searchMessages" else { return .request("ok") }
            let older = query["offset"].string == "older"
            return .request("foundMessages", ["messages": .array(Array(older ? messages[150...] : messages[..<150])),
                "next_offset": .string(older ? "" : "older")])
        }
        let batches = CatalogBatches()
        try await TelegramCatalogSearch(transport: transport).search(context: context(title: "Example", episode: nil)) { await batches.set($0) }
        let items = await batches.items
        #expect(items.count == 300)
        // The older exact title outranks newer partial titles. Equal-score
        // matches retain descending dates across duplicate query/filter pages.
        #expect(items.map(\.messageID) == [1] + Array(stride(from: Int64(300), through: 2, by: -1)))
    }
    @MainActor @Test func unavailableProviderDoesNotHideOtherSources() async {
        let model = TitleSourcesModel()
        await model.scan(context: context(), providers: [CatalogFixtureProvider(id: "works", fails: false), CatalogFixtureProvider(id: "fails", fails: true)], store: TelegramStore(transport: TelegramFixtureTransport()), pages: 1)
        #expect(model.web.map(\.id) == ["works"])
        #expect(model.statuses["fails"] == "Unavailable")
        #expect(model.statuses["telegram"] == "Sign in to include Telegram")
        #expect(!model.searching)
    }
}
