// Adapted for Velagram iOS, November 2026. See NOTICE and LICENSE.
import Foundation

@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var watchlist: [MediaItem] = []
    @Published private(set) var progress: [WatchProgress] = []
    @Published private(set) var watchedEpisodes: Set<WatchedEpisode> = []

    var completedSeriesRequests: [PlaybackRequest] {
        completedSeriesCheckpoints.values
            .filter { ($0.episode?.seasonNumber ?? 0) > 0 && !dismissedSeriesKeys.contains(seriesKey(for: $0.media)) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { PlaybackRequest(media: $0.media, episode: $0.episode) }
    }

    /// Repair legacy selections lost when specials were included in the main episode order.
    func recoverLegacySeriesSelections(additionalMedia: [MediaItem] = []) {
        let knownMedia = additionalMedia + progress.map(\.media) + watchlist
        for media in knownMedia where media.kind == .series {
            let key = seriesKey(for: media)
            guard latestProgress(for: media) == nil,
                  !dismissedSeriesKeys.contains(key),
                  (completedSeriesCheckpoints[key]?.episode?.seasonNumber ?? 0) == 0 else { continue }
            let history = watchedEpisodes.filter { $0.providerID == media.providerID && $0.showID == media.id }
            guard history.contains(where: { $0.seasonNumber == 0 }),
                  let last = history.filter({ $0.seasonNumber > 0 }).max(by: {
                      ($0.seasonNumber, $0.episodeNumber) < ($1.seasonNumber, $1.episodeNumber)
                  }) else { continue }
            let episode = MediaEpisode(
                id: "\(media.id)/recovered-s\(last.seasonNumber)e\(last.episodeNumber)",
                providerID: media.providerID, showID: media.id,
                seasonNumber: last.seasonNumber, number: last.episodeNumber,
                title: nil, overview: nil, posterURL: nil
            )
            rememberCompletedSeries(PlaybackRequest(media: media, episode: episode))
        }
    }

    var continueWatching: [WatchProgress] {
        progress.filter { value in
            guard value.media.kind == .series else { return true }
            guard value.episode?.seasonNumber != 0 else { return false }
            return currentSeriesProgressKeys[seriesKey(for: value.media)] == progressKey(for: value)
        }
    }

    private let progressWriter = PlaybackProgressWriter()
    func flushPlaybackProgress() async { await progressWriter.flush() }

    private let fileManager: FileManager
    private let directory: URL
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()
    private var currentSeriesProgressKeys: [String: String] = [:]
    private var playbackRates: [String: Double] = [:]
    private var sourcePreferences: [String: PlaybackSourcePreference] = [:]
    private var subtitleVisibilityPreferences: [String: Bool] = [:]
    private var subtitleSelectionPreferences: [String: SubtitleSelectionPreference] = [:]
    private var playerZoomedToFillByTitle: [String: Bool] = [:]
    private var dismissedSeriesKeys: Set<String> = []
    private var completedSeriesCheckpoints: [String: WatchProgress] = [:]
    private var subtitleSyncVersionsByContent: [String: [SubtitleSyncVersion]] = [:]

    init(fileManager: FileManager = .default, directory: URL? = nil) {
        self.fileManager = fileManager
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        // Keep the pre-rebrand directory so an in-place Velagram update retains every user's library.
        self.directory = directory
            ?? support.appending(path: "Velagram", directoryHint: .isDirectory)
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        load()
    }

    func reconcileEpisodes(_ episodes: [MediaEpisode], in show: MediaItem) {
        var changed = false
        for index in progress.indices {
            let previous = progress[index]
            guard sameTitle(previous.media, as: show), let old = previous.episode,
                  let episode = episodes.first(where: {
                      $0.seasonNumber == old.seasonNumber && $0.number == old.number
                  }), old != episode else { continue }
            progress[index] = WatchProgress(
                contentID: episode.id, providerID: show.providerID, media: show, episode: episode,
                position: previous.position, duration: previous.duration, updatedAt: previous.updatedAt
            )
            if currentSeriesProgressKeys[seriesKey(for: previous.media)] == progressKey(for: previous) {
                currentSeriesProgressKeys[seriesKey(for: show)] = progressKey(for: progress[index])
            }
            changed = true
        }
        if changed { saveProgress() }
    }

    func exportUserData() async throws -> Data {
        await flushPlaybackProgress()
        await VelagramStore.shared.flushPlaybackProgress()
        return try backupService.exportData()
    }

    func backupSummary(for data: Data) throws -> UserDataBackupSummary {
        try backupService.summary(for: data)
    }

    func importUserData(_ data: Data) async throws {
        await flushPlaybackProgress()
        await VelagramStore.shared.flushPlaybackProgress()
        try backupService.restore(from: data)
        load()
        VelagramStore.shared.restorePreferences()
        TelegramDownloads.shared.reload()
        TelegramStore.shared.restorePreferences()
    }

    func isInWatchlist(_ item: MediaItem) -> Bool {
        watchlist.contains { $0.id == item.id && $0.providerID == item.providerID }
    }

    func toggleWatchlist(_ item: MediaItem) {
        if let index = watchlist.firstIndex(where: { $0.id == item.id && $0.providerID == item.providerID }) {
            watchlist.remove(at: index)
        } else {
            watchlist.insert(item, at: 0)
        }
        save(watchlist, to: "watchlist.json")
    }

    func resumePosition(for request: PlaybackRequest) -> Double {
        progress(for: request)?.position ?? 0
    }

    func playbackRate(for request: PlaybackRequest, defaultRate: Double) -> Double {
        playbackRates[titleKey(for: request.media)] ?? defaultRate
    }

    func updatePlaybackRate(_ rate: Double, for request: PlaybackRequest) {
        guard rate.isFinite, rate > 0 else { return }
        playbackRates[titleKey(for: request.media)] = rate
        savePlaybackRates()
    }

    @Published private(set) var playedSources: [String: [String]] = [:]

    private func sourceHistoryKey(_ request: PlaybackRequest) -> String {
        request.media.artworkIdentityKey + ":" + (request.episode.map { "s\($0.seasonNumber)e\($0.number)" } ?? "movie")
    }

    func sourceHistory(for request: PlaybackRequest) -> [String] {
        playedSources[sourceHistoryKey(request)] ?? []
    }

    func recordPlayedSource(_ id: String, for request: PlaybackRequest) {
        let key = sourceHistoryKey(request)
        guard playedSources[key]?.first != id else { return }
        playedSources[key] = [id] + (playedSources[key] ?? []).filter { $0 != id }
        progressWriter.write(playedSources, to: directory.appending(path: "played-sources.json"))
    }

    func sourcePreference(for request: PlaybackRequest) -> PlaybackSourcePreference? {
        sourcePreferences[titleKey(for: request.media)]
    }

    func updateSourcePreference(_ preference: PlaybackSourcePreference?, for request: PlaybackRequest) {
        sourcePreferences[titleKey(for: request.media)] = preference
        save(sourcePreferences, to: "playback-source-preferences.json")
    }

    func subtitleVisibilityPreference(for request: PlaybackRequest) -> Bool? {
        subtitleVisibilityPreferences[titleKey(for: request.media)]
    }

    func updateSubtitleVisibilityPreference(_ isEnabled: Bool, for request: PlaybackRequest) {
        subtitleVisibilityPreferences[titleKey(for: request.media)] = isEnabled
        save(subtitleVisibilityPreferences, to: "subtitle-visibility-preferences.json")
    }

    func subtitleSelectionPreference(for request: PlaybackRequest) -> SubtitleSelectionPreference? {
        subtitleSelectionPreferences[progressKey(for: request)]
    }

    func updateSubtitleSelectionPreference(
        _ preference: SubtitleSelectionPreference,
        for request: PlaybackRequest
    ) {
        subtitleSelectionPreferences[progressKey(for: request)] = preference
        save(subtitleSelectionPreferences, to: "subtitle-selection-preferences.json")
    }

    func isPlayerZoomedToFill(for request: PlaybackRequest) -> Bool {
        playerZoomedToFillByTitle[titleKey(for: request.media)] ?? false
    }

    func updatePlayerZoomedToFill(_ isZoomedToFill: Bool, for request: PlaybackRequest) {
        playerZoomedToFillByTitle[titleKey(for: request.media)] = isZoomedToFill
        savePlayerZoomPreferences()
    }

    func subtitleSyncVersions(for request: PlaybackRequest) -> [SubtitleSyncVersion] {
        (subtitleSyncVersionsByContent[progressKey(for: request)] ?? [])
            .sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    func saveSubtitleSyncVersion(
        subtitle: SubtitleSource,
        offset: Double,
        for request: PlaybackRequest,
        now: Date = Date()
    ) -> SubtitleSyncVersion? {
        let version = SubtitleSyncVersion(subtitle: subtitle, offset: offset, createdAt: now)
        guard version.offsetTenths != 0 else { return nil }
        let key = progressKey(for: request)
        subtitleSyncVersionsByContent[key, default: []].append(version)
        saveSubtitleSyncVersions()
        return version
    }

    func deleteSubtitleSyncVersion(_ versionID: UUID, for request: PlaybackRequest) {
        let key = progressKey(for: request)
        subtitleSyncVersionsByContent[key]?.removeAll { $0.id == versionID }
        if subtitleSyncVersionsByContent[key]?.isEmpty == true {
            subtitleSyncVersionsByContent.removeValue(forKey: key)
        }
        saveSubtitleSyncVersions()
    }

    func latestProgress(for item: MediaItem) -> WatchProgress? {
        if item.kind == .series {
            guard let currentKey = currentSeriesProgressKeys[seriesKey(for: item)] else { return nil }
            return progress.first {
                sameTitle($0.media, as: item) && progressKey(for: $0) == currentKey
            }
        }
        return progress.first { value in
            value.episode == nil && sameTitle(value.media, as: item)
        }
    }

    func progress(for request: PlaybackRequest) -> WatchProgress? {
        progress.first { value in progressMatches(value, request: request) }
    }

    func progress(for episode: MediaEpisode, in item: MediaItem) -> WatchProgress? {
        progress(for: PlaybackRequest(media: item, episode: episode))
    }

    func isWatched(_ episode: MediaEpisode, in item: MediaItem) -> Bool {
        watchedEpisodes.contains { $0.matches(episode, in: item) }
    }

    func isWatched(_ request: PlaybackRequest) -> Bool {
        guard let episode = request.episode else { return false }
        return isWatched(episode, in: request.media)
    }

    func markPlaybackStarted(request: PlaybackRequest) {
        let wasWatched = isWatched(request)
        let existing = wasWatched ? nil : progress(for: request)
        if wasWatched {
            watchedEpisodes.remove(WatchedEpisode(request: request))
            saveWatchedEpisodes()
        }
        removeProgress(for: request)
        let value = WatchProgress(
            contentID: request.contentID,
            providerID: request.media.providerID,
            media: request.media,
            episode: request.episode,
            position: existing?.position ?? 0,
            duration: existing?.duration ?? 0,
            updatedAt: Date()
        )
        progress.insert(value, at: 0)
        setAsCurrentIfSeries(value)
        saveProgress()
    }

    func removeProgress(_ value: WatchProgress) {
        let key = progressKey(for: value)
        if value.media.kind == .series {
            let series = seriesKey(for: value.media)
            dismissedSeriesKeys.insert(series)
            completedSeriesCheckpoints.removeValue(forKey: series)
            save(dismissedSeriesKeys, to: "dismissed-series.json")
        }
        progress.removeAll { progressKey(for: $0) == key }
        if value.media.kind == .series,
           currentSeriesProgressKeys[seriesKey(for: value.media)] == key {
            currentSeriesProgressKeys.removeValue(forKey: seriesKey(for: value.media))
        }
        playbackRates.removeValue(forKey: titleKey(for: value.media))
        sourcePreferences.removeValue(forKey: titleKey(for: value.media))
        save(sourcePreferences, to: "playback-source-preferences.json")
        subtitleVisibilityPreferences.removeValue(forKey: titleKey(for: value.media))
        save(subtitleVisibilityPreferences, to: "subtitle-visibility-preferences.json")
        subtitleSelectionPreferences.removeValue(forKey: key)
        save(subtitleSelectionPreferences, to: "subtitle-selection-preferences.json")
        playerZoomedToFillByTitle.removeValue(forKey: titleKey(for: value.media))
        saveProgress()
        savePlaybackRates()
        savePlayerZoomPreferences()
    }

    func updateProgress(request: PlaybackRequest, position: Double, duration: Double) {
        guard position.isFinite, duration.isFinite, duration > 0 else { return }
        let value = WatchProgress(
            contentID: request.contentID,
            providerID: request.media.providerID,
            media: request.media,
            episode: request.episode,
            position: position,
            duration: duration,
            updatedAt: Date()
        )
        removeProgress(for: request)
        if request.episode != nil || value.fraction < 0.95 {
            progress.insert(value, at: 0)
            setAsCurrentIfSeries(value)
        }
        saveProgress()
    }

    func markFinished(request: PlaybackRequest, nextRequest: PlaybackRequest?) {
        if request.episode != nil {
            markWatched(request: request)
        } else {
            removeProgress(for: request)
            saveProgress()
        }
        guard request.episode?.seasonNumber != 0 else { return }
        if let nextRequest {
            promoteToContinueWatching(nextRequest)
        } else if request.episode != nil {
            rememberCompletedSeries(request)
        }
    }

    func markWatched(request: PlaybackRequest) {
        markWatched(requests: [request])
    }

    func markWatched(requests: [PlaybackRequest]) {
        let episodeRequests = requests.filter { $0.episode != nil }
        guard !episodeRequests.isEmpty else { return }

        // Retain a retry point before removing the current selection, even if next-episode lookup fails.
        for request in episodeRequests where request.episode?.seasonNumber != 0 {
            if let current = latestProgress(for: request.media), progressMatches(current, request: request) {
                rememberCompletedSeries(request)
            }
        }
        episodeRequests.forEach { watchedEpisodes.insert(WatchedEpisode(request: $0)) }
        let removedProgressKeys = Set(progress.compactMap { value in
            episodeRequests.contains { progressMatches(value, request: $0) }
                ? progressKey(for: value)
                : nil
        })
        progress.removeAll { value in
            episodeRequests.contains { progressMatches(value, request: $0) }
        }
        currentSeriesProgressKeys = currentSeriesProgressKeys.filter {
            !removedProgressKeys.contains($0.value)
        }
        saveWatchedEpisodes()
        saveProgress()
    }

    func markPreviousEpisodesWatched(
        requests: [PlaybackRequest],
        selectedRequest: PlaybackRequest
    ) {
        guard let selectedEpisode = selectedRequest.episode else { return }
        let currentEpisode = latestProgress(for: selectedRequest.media)?.episode
        let shouldPromoteSelectedEpisode = currentEpisode.map {
            ($0.seasonNumber, $0.number) <
                (selectedEpisode.seasonNumber, selectedEpisode.number)
        } ?? true

        markWatched(requests: requests.filter {
            guard let episode = $0.episode else { return false }
            return (episode.seasonNumber == 0) == (selectedEpisode.seasonNumber == 0) &&
                (episode.seasonNumber, episode.number) < (selectedEpisode.seasonNumber, selectedEpisode.number)
        })
        if shouldPromoteSelectedEpisode {
            promoteToContinueWatching(selectedRequest)
        }
    }

    func markUnwatched(request: PlaybackRequest) {
        markUnwatched(requests: [request])
    }

    func markUnwatched(requests: [PlaybackRequest]) {
        for request in requests {
            watchedEpisodes.remove(WatchedEpisode(request: request))
        }
        saveWatchedEpisodes()
    }

    func promoteToContinueWatching(_ request: PlaybackRequest) {
        guard request.episode?.seasonNumber != 0 else { return }
        let existing = progress(for: request)
        removeProgress(for: request)
        let value = WatchProgress(
            contentID: request.contentID,
            providerID: request.media.providerID,
            media: request.media,
            episode: request.episode,
            position: existing?.position ?? 0,
            duration: existing?.duration ?? 0,
            updatedAt: Date()
        )
        progress.insert(value, at: 0)
        setAsCurrentIfSeries(value)
        completedSeriesCheckpoints = completedSeriesCheckpoints.filter {
            !sameTitle($0.value.media, as: request.media)
        }
        saveProgress()
    }

    func deferUnavailableNextUp(_ value: WatchProgress) {
        guard value.isNextUp, let unavailableEpisode = value.episode else { return }
        let request = PlaybackRequest(media: value.media, episode: unavailableEpisode)
        let key = progressKey(for: value)
        removeProgress(for: request)

        let showKey = seriesKey(for: value.media)
        if currentSeriesProgressKeys[showKey] == key {
            currentSeriesProgressKeys.removeValue(forKey: showKey)
        }

        let previousWatchedEpisode = watchedEpisodes
            .filter {
                $0.providerID == value.media.providerID &&
                    $0.showID == value.media.id &&
                    ($0.seasonNumber, $0.episodeNumber) <
                        (unavailableEpisode.seasonNumber, unavailableEpisode.number)
            }
            .max {
                ($0.seasonNumber, $0.episodeNumber) < ($1.seasonNumber, $1.episodeNumber)
            }

        if let previousWatchedEpisode {
            let episode = MediaEpisode(
                id: "\(value.media.id)/completed-s\(previousWatchedEpisode.seasonNumber)e\(previousWatchedEpisode.episodeNumber)",
                providerID: value.media.providerID,
                showID: value.media.id,
                seasonNumber: previousWatchedEpisode.seasonNumber,
                number: previousWatchedEpisode.episodeNumber,
                title: nil,
                overview: nil,
                posterURL: nil
            )
            completedSeriesCheckpoints[showKey] = WatchProgress(
                contentID: episode.id,
                providerID: value.media.providerID,
                media: value.media,
                episode: episode,
                position: 0,
                duration: 0,
                updatedAt: Date()
            )
        }
        saveProgress()
    }

    private func load() {
        watchlist = []
        progress = []
        watchedEpisodes = []
        currentSeriesProgressKeys = [:]
        playbackRates = [:]
        sourcePreferences = [:]
        playedSources = read([String: [String]].self, from: "played-sources.json") ?? [:]
        subtitleVisibilityPreferences = [:]
        subtitleSelectionPreferences = [:]
        playerZoomedToFillByTitle = [:]
        completedSeriesCheckpoints = [:]
        subtitleSyncVersionsByContent = [:]
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if let storedWatchlist = read([MediaItem].self, from: "watchlist.json") {
            watchlist = storedWatchlist
        } else {
            watchlist = read([MediaItem].self, from: "favorites.json") ?? []
            if !watchlist.isEmpty {
                save(watchlist, to: "watchlist.json")
            }
        }
        dismissedSeriesKeys = read(Set<String>.self, from: "dismissed-series.json") ?? []
        watchedEpisodes = Set(read([WatchedEpisode].self, from: "watched-episodes.json") ?? [])
        let storedProgress = (read([WatchProgress].self, from: "progress.json") ?? [])
            .sorted { $0.updatedAt > $1.updatedAt }
        var seen = Set<String>()
        progress = storedProgress.filter { value in
            guard seen.insert(progressKey(for: value)).inserted else { return false }
            guard let episode = value.episode else { return true }
            return !isWatched(episode, in: value.media)
        }
        let storedCurrentSeriesProgressKeys = read([String: String].self, from: "continue-watching.json")
        if let storedCurrentSeriesProgressKeys {
            let selectedProgressKeys = Set(storedCurrentSeriesProgressKeys.values)
            for value in progress where value.episode?.seasonNumber != 0 && selectedProgressKeys.contains(progressKey(for: value)) {
                let key = seriesKey(for: value.media)
                if currentSeriesProgressKeys[key] == nil {
                    currentSeriesProgressKeys[key] = progressKey(for: value)
                }
            }
            // A legacy special may have replaced an otherwise valid regular resume selection.
            for special in storedProgress where special.episode?.seasonNumber == 0 && selectedProgressKeys.contains(progressKey(for: special)) {
                let key = seriesKey(for: special.media)
                if currentSeriesProgressKeys[key] == nil,
                   let regular = progress.first(where: {
                       sameTitle($0.media, as: special.media) && ($0.episode?.seasonNumber ?? 0) > 0
                   }) {
                    currentSeriesProgressKeys[key] = progressKey(for: regular)
                }
            }
        } else {
            currentSeriesProgressKeys = migratedCurrentSeriesProgressKeys()
        }
        sourcePreferences = read([String: PlaybackSourcePreference].self, from: "playback-source-preferences.json") ?? [:]
        subtitleVisibilityPreferences = read(
            [String: Bool].self,
            from: "subtitle-visibility-preferences.json"
        ) ?? [:]
        subtitleSelectionPreferences = read(
            [String: SubtitleSelectionPreference].self,
            from: "subtitle-selection-preferences.json"
        ) ?? [:]
        playbackRates = read([String: Double].self, from: "playback-rates.json") ?? [:]
        playerZoomedToFillByTitle = read(
            [String: Bool].self,
            from: "player-zoom-preferences.json"
        ) ?? [:]
        completedSeriesCheckpoints = read(
            [String: WatchProgress].self,
            from: "completed-series.json"
        ) ?? [:]
        recoverLegacySeriesSelections(additionalMedia: storedProgress.map(\.media))
        subtitleSyncVersionsByContent = read(
            [String: [SubtitleSyncVersion]].self,
            from: "subtitle-sync-versions.json"
        ) ?? [:]
        if progress != storedProgress || currentSeriesProgressKeys != storedCurrentSeriesProgressKeys {
            saveProgress()
        }
    }

    private func removeProgress(for request: PlaybackRequest) {
        progress.removeAll { value in progressMatches(value, request: request) }
    }

    private func progressKey(for value: WatchProgress) -> String {
        value.media.kind == .series
            ? "\(value.providerID):series:\(value.media.id):\(value.contentID)"
            : "\(value.providerID):movie:\(value.contentID)"
    }

    private func progressKey(for request: PlaybackRequest) -> String {
        request.media.kind == .series
            ? "\(request.media.providerID):series:\(request.media.id):\(request.contentID)"
            : "\(request.media.providerID):movie:\(request.contentID)"
    }

    private func seriesKey(for item: MediaItem) -> String {
        if let tmdbID = item.tmdbID {
            return "tmdb:series:\(tmdbID)"
        }
        return "\(item.providerID):series:\(item.id)"
    }

    private func titleKey(for item: MediaItem) -> String {
        "\(item.providerID):\(item.kind.rawValue):\(item.id)"
    }

    private func setAsCurrentIfSeries(_ value: WatchProgress) {
        guard value.media.kind == .series, value.episode?.seasonNumber != 0 else { return }
        let key = seriesKey(for: value.media)
        dismissedSeriesKeys.remove(key)
        save(dismissedSeriesKeys, to: "dismissed-series.json")
        currentSeriesProgressKeys[key] = progressKey(for: value)
    }

    private func migratedCurrentSeriesProgressKeys() -> [String: String] {
        var result: [String: String] = [:]
        for value in progress where value.media.kind == .series && value.episode?.seasonNumber != 0 {
            let key = seriesKey(for: value.media)
            if result[key] == nil { result[key] = progressKey(for: value) }
        }
        return result
    }

    private func rememberCompletedSeries(_ request: PlaybackRequest) {
        guard request.media.kind == .series, let episode = request.episode, episode.seasonNumber > 0 else { return }
        completedSeriesCheckpoints[seriesKey(for: request.media)] = WatchProgress(
            contentID: request.contentID,
            providerID: request.media.providerID,
            media: request.media,
            episode: request.episode,
            position: 0,
            duration: 0,
            updatedAt: Date()
        )
        saveProgress()
    }

    private func saveProgress() {
        progressWriter.write(progress, to: directory.appending(path: "progress.json"))
        progressWriter.write(currentSeriesProgressKeys, to: directory.appending(path: "continue-watching.json"))
        progressWriter.write(completedSeriesCheckpoints, to: directory.appending(path: "completed-series.json"))
    }

    private func saveWatchedEpisodes() {
        let sorted = watchedEpisodes.sorted {
            if $0.providerID != $1.providerID { return $0.providerID < $1.providerID }
            if $0.showID != $1.showID { return $0.showID < $1.showID }
            if $0.seasonNumber != $1.seasonNumber { return $0.seasonNumber < $1.seasonNumber }
            return $0.episodeNumber < $1.episodeNumber
        }
        progressWriter.write(sorted, to: directory.appending(path: "watched-episodes.json"))
    }

    private func savePlaybackRates() {
        save(playbackRates, to: "playback-rates.json")
    }

    private func savePlayerZoomPreferences() {
        save(playerZoomedToFillByTitle, to: "player-zoom-preferences.json")
    }

    private func saveSubtitleSyncVersions() {
        save(subtitleSyncVersionsByContent, to: "subtitle-sync-versions.json")
    }

    private func progressMatches(_ value: WatchProgress, request: PlaybackRequest) -> Bool {
        guard sameTitle(value.media, as: request.media) else { return false }
        guard let requestedEpisode = request.episode else {
            return value.episode == nil
        }
        guard let savedEpisode = value.episode else { return false }
        return value.contentID == request.contentID || (
            savedEpisode.seasonNumber == requestedEpisode.seasonNumber &&
            savedEpisode.number == requestedEpisode.number
        )
    }

    private func sameTitle(_ lhs: MediaItem, as rhs: MediaItem) -> Bool {
        guard lhs.kind == rhs.kind else { return false }
        if let lhsTMDbID = lhs.tmdbID, let rhsTMDbID = rhs.tmdbID {
            return lhsTMDbID == rhsTMDbID
        }
        return lhs.providerID == rhs.providerID && lhs.id == rhs.id
    }

    private func read<T: Decodable>(_ type: T.Type, from filename: String) -> T? {
        guard let data = try? Data(contentsOf: directory.appending(path: filename)) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, to filename: String) {
        guard let data = try? encoder.encode(value) else { return }
        let destination = directory.appending(path: filename)
        let temporary = destination.appendingPathExtension("tmp")
        do {
            try data.write(to: temporary, options: .atomic)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
        }
    }

    private var backupService: UserDataBackupService {
        UserDataBackupService(
            applicationSupportDirectory: directory,
            fileManager: fileManager,
            preferencesDomain: Bundle.main.bundleIdentifier ?? "com.refael.Velagram",
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                ?? "Unknown"
        )
    }
}

/// Orders immutable progress snapshots without encoding or touching disk on the UI actor.
/// The tail is shared by all mutations of a store, so an older close checkpoint cannot
/// overwrite a newer episode/profile checkpoint. Call flush at lifecycle boundaries/tests.
@MainActor final class PlaybackProgressWriter {
    private var tail: Task<Void, Never>?
    private func enqueue(_ operation: @escaping @Sendable () -> Void) {
        let previous = tail
        tail = Task.detached(priority: .utility) {
            await previous?.value
            operation()
        }
    }
    func write<T: Encodable & Sendable>(_ snapshot: T, to url: URL) {
        enqueue {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch { NSLog("Playback progress write failed: %@", error.localizedDescription) }
        }
    }
    func write<T: Encodable & Sendable>(_ snapshot: T, defaults: UserDefaults, key: String) {
        let destination = PlaybackDefaultsDestination(defaults)
        enqueue {
            do { destination.defaults.set(try JSONEncoder().encode(snapshot), forKey: key) }
            catch { NSLog("Playback progress encoding failed: %@", error.localizedDescription) }
        }
    }
    func flush() async { await tail?.value }
}

/// UserDefaults supports concurrent access; the wrapper transfers only its reference.
private final class PlaybackDefaultsDestination: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) { self.defaults = defaults }
}
