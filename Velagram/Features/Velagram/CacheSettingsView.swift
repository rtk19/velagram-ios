import SwiftUI

struct CacheSettingsView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(VideoCacheRetention.defaultsKey) private var retention = 7
    @AppStorage(CacheManager.sizeLimitKey) private var sizeLimitGB = 0
    @AppStorage("cache.lastCleaned") private var lastCleaned: Double = 0
    @State private var telegram = TelegramStore.shared
    @State private var overview = CacheOverview()
    @State private var loading = false
    @State private var cleaning = false
    @State private var clearDownloads = false
    @State private var confirmation: CacheCleanup?
    @State private var notice: String?
    @State private var failure: String?
    private var busy: Bool { loading || cleaning }
    private var transport: (any TelegramTransport)? { telegram.ready ? telegram.transport : nil }
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Text(bytes(overview.total)).font(.system(.largeTitle, design: .rounded).bold()).monospacedDigit()
                        .accessibilityIdentifier("cache.total")
                    Text("Reclaimable cache").font(.subheadline).foregroundStyle(.secondary)
                    if overview.total > 0 {
                        GeometryReader { geometry in
                            HStack(spacing: 2) {
                                segment(overview.video, .blue, geometry.size.width)
                                segment(overview.images, .purple, geometry.size.width)
                                segment(overview.subtitles, .orange, geometry.size.width)
                                segment(overview.other, .gray, geometry.size.width)
                            }.clipShape(Capsule())
                        }.frame(height: 8).accessibilityHidden(true)
                    }
                }.padding(.vertical, 8)
                usage("Video & Telegram files", symbol: "film", value: overview.video, tint: .blue)
                usage("Artwork & thumbnails", symbol: "photo", value: overview.images, tint: .purple)
                usage("Subtitles", symbol: "captions.bubble", value: overview.subtitles, tint: .orange)
                usage("Other cache & logs", symbol: "internaldrive", value: overview.other, tint: .gray)
                LabeledContent("Device free space", value: bytes(overview.available))
                if lastCleaned > 0 { LabeledContent("Last cleaned") { Text(Date(timeIntervalSince1970: lastCleaned), style: .relative).foregroundStyle(.secondary) } }
                Button { Task { await refresh() } } label: {
                    HStack { Label("Refresh usage", systemImage: "arrow.clockwise"); Spacer(); if loading { ProgressView() } }
                }.disabled(busy).accessibilityIdentifier("cache.refresh")
            } header: { Text("Storage overview") } footer: {
                Text(overview.telegramAvailable ? "Shows disk space used by downloaded cache, including partial videos. Video documents are included with videos." : "Telegram cache is grouped under Video & Telegram files until detailed usage is available.")
            }.listRowBackground(VelagramTheme.surface)
            Section {
                Picker("Keep unused video cache", selection: $retention) {
                    ForEach(VideoCacheRetention.allCases) { Text($0.title).tag($0.rawValue) }
                }.accessibilityIdentifier("cache.retention")
                Picker("Maximum video cache", selection: $sizeLimitGB) {
                    Text("Unlimited").tag(0)
                    ForEach([1, 2, 5, 10, 20], id: \.self) { Text("\($0) GB").tag($0) }
                }.accessibilityIdentifier("cache.limit")
                Text("Unused videos are removed when Velagram opens or returns to the foreground. Cleanup waits while you play, cast, or download. A size limit can remove older files sooner.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Automatic video cleanup") } footer: { Text("Saved offline downloads are excluded. Videos removed from cache can be streamed again.") }
                .disabled(cleaning).listRowBackground(VelagramTheme.surface)
            Section {
                cleanupButton(.videos, symbol: "film")
                cleanupButton(.images, symbol: "photo")
                cleanupButton(.subtitles, symbol: "captions.bubble")
                cleanupButton(.all, symbol: "trash")
            } header: { Text("Clear cache") } footer: {
                Text("Clears temporary files only. Your Telegram login, watch history, favorites, playlists, subtitle sync settings, and saved offline downloads are kept. Cache from Telegram chats with active downloads or playback is kept until they finish.")
            }.disabled(busy).listRowBackground(VelagramTheme.surface)
            Section {
                LabeledContent("Saved offline videos", value: bytes(overview.savedDownloads))
                NavigationLink("Manage offline downloads") { DownloadsView(store: telegram) }
                Button("Delete all downloads", role: .destructive) { clearDownloads = true }.disabled(busy || overview.savedDownloads == 0)
            } header: { Text("Offline downloads") } footer: { Text("Manage saved videos separately; Clear all cache does not delete them.") }
                .listRowBackground(VelagramTheme.surface)
            WatchedCleanupSettings()
            if cleaning { Section { HStack { ProgressView(); Text("Clearing cache…") } } }
            if let notice { Section { Text(notice).foregroundStyle(.secondary) } }
        }
        .scrollContentBackground(.hidden).background(environment.theme.backgroundGradient)
        .refreshable { await refresh() }
        .navigationTitle("Cache & Storage").navigationBarTitleDisplayMode(.inline)
        .task { environment.playbackPreloader.cancel(reason: "Cache management"); await telegram.start(); await refresh() }
        .onChange(of: telegram.ready) { _, _ in Task { await refresh() } }
        .onChange(of: retention) { _, _ in applyPolicy() }
        .onChange(of: sizeLimitGB) { _, _ in applyPolicy() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await refresh() } } }
        .confirmationDialog(confirmation?.title ?? "Clear cache", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible) {
            if let action = confirmation {
                Button(action.title, role: .destructive) { confirmation = nil; Task { await clear(action) } }
            }
            Button("Cancel", role: .cancel) { confirmation = nil }
        } message: { Text("Cached files will download again when needed. Your account and saved offline videos will stay on this device.") }
        .confirmationDialog("Delete all saved downloads?", isPresented: $clearDownloads, titleVisibility: .visible) {
            Button("Delete downloads", role: .destructive) {
                do { try TelegramDownloads.shared.clearDownloads(); Task { await refresh() } }
                catch { failure = error.localizedDescription }
            }
        } message: { Text("Cached videos and watch history are kept. Saved downloads will need to be downloaded again.") }
        .alert("Cache management", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) { Button("OK") { failure = nil } } message: { Text(failure ?? "") }
    }
    private func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
    private func usage(_ title: String, symbol: String, value: Int64, tint: Color) -> some View {
        HStack { Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(tint) }; Spacer(); Text(bytes(value)).foregroundStyle(.secondary).monospacedDigit() }
    }
    private func segment(_ value: Int64, _ color: Color, _ width: CGFloat) -> some View {
        color.frame(width: max(0, (width - 6) * CGFloat(value) / CGFloat(max(1, overview.total))))
    }
    private func cleanupButton(_ action: CacheCleanup, symbol: String) -> some View {
        Button(role: action == .all ? .destructive : nil) { confirmation = action } label: { Label(action.title, systemImage: symbol) }
            .accessibilityIdentifier("cache.clear.\(action.rawValue)")
    }
    private func refresh() async {
        guard !busy else { return }; loading = true; defer { loading = false }
        overview = await CacheManager.shared.overview(transport: transport)
    }
    private func clear(_ action: CacheCleanup) async {
        cleaning = true; notice = nil
        environment.playbackPreloader.cancel(reason: "Cache cleanup")
        do {
            try await CacheManager.shared.clear(action, transport: transport)
            if action == .images || action == .all { await environment.clearArtworkCache() }
            if action == .images || action == .all { telegram.thumbnails = [:] }
            notice = "Cache cleared. Cached content may download again as you browse."
        } catch { failure = error.localizedDescription }
        cleaning = false; await refresh()
    }
    private func applyPolicy() {
        notice = "Video cache policy saved. It will be applied at the next idle foreground check."
        guard let transport else { return }
        Task { await CacheManager.shared.maintain(transport: transport, force: true); await refresh() }
    }
}

/// Manual "mark watched" cleanup choices. A title rule takes precedence over
/// the global default; marking watched and deleting local data remain separate.
enum WatchedCleanupPolicy: String, CaseIterable, Identifiable {
    case ask, always, never
    var id: String { rawValue }
    var title: String { switch self { case .ask: "Ask every time"; case .always: "Always delete"; case .never: "Never delete" } }
}
struct WatchedCleanupPreferences {
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    static let globalKey = "storage.watchedCleanup.policy"
    static let titlesKey = "storage.watchedCleanup.titles"
    static let namesKey = "storage.watchedCleanup.titleNames"
    var global: WatchedCleanupPolicy { WatchedCleanupPolicy(rawValue: defaults.string(forKey: Self.globalKey) ?? "") ?? .ask }
    func policy(for media: MediaItem) -> WatchedCleanupPolicy {
        let rules = defaults.dictionary(forKey: Self.titlesKey) as? [String: String] ?? [:]
        return rules[media.artworkIdentityKey].flatMap(WatchedCleanupPolicy.init(rawValue:)) ?? global
    }
    func set(_ policy: WatchedCleanupPolicy, title: MediaItem? = nil) {
        guard let title else { defaults.set(policy.rawValue, forKey: Self.globalKey); return }
        var rules = defaults.dictionary(forKey: Self.titlesKey) as? [String: String] ?? [:]
        var names = defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        rules[title.artworkIdentityKey] = policy.rawValue; names[title.artworkIdentityKey] = title.title
        defaults.set(rules, forKey: Self.titlesKey); defaults.set(names, forKey: Self.namesKey)
    }
}
@MainActor @Observable final class WatchedEpisodeCleanupFlow {
    struct Prompt: Identifiable {
        let id = UUID()
        let requests: [PlaybackRequest]
        let bytes: Int64
        var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    }
    var prompt: Prompt?
    var error: String?
    private var generation = UUID()
    func offer(_ requests: [PlaybackRequest]) {
        let token = UUID(); generation = token
        Task {
            let preferences = WatchedCleanupPreferences()
            let wanted = requests.filter { preferences.policy(for: $0.media) != .never }
            let automatic = wanted.filter { preferences.policy(for: $0.media) == .always }
            let ask = wanted.filter { preferences.policy(for: $0.media) == .ask }
            if !automatic.isEmpty { await remove(automatic) }
            guard !ask.isEmpty else { return }
            let bytes = TelegramDownloads.shared.episodeStorageBytes(ask, store: .shared)
                + (await SubtitleRenditionCache.shared.storageBytes(contentIDs: Set(ask.map(\.contentID))))
            guard token == generation else { return }
            prompt = Prompt(requests: ask, bytes: bytes)
        }
    }
    func choose(_ policy: WatchedCleanupPolicy?, delete: Bool, forTitle: Bool = false) {
        guard let prompt else { return }; self.prompt = nil
        if let policy { WatchedCleanupPreferences().set(policy, title: forTitle ? prompt.requests.first?.media : nil) }
        if delete { Task { await remove(prompt.requests) } }
    }
    private func remove(_ requests: [PlaybackRequest]) async {
        do {
            for request in requests { try await TelegramDownloads.shared.deleteEpisodeArtifacts(request, store: .shared) }
            await SubtitleRenditionCache.shared.remove(contentIDs: Set(requests.map(\.contentID)))
        } catch { self.error = error.localizedDescription }
    }
}
struct WatchedEpisodeCleanupPresenter: ViewModifier {
    @Bindable var flow: WatchedEpisodeCleanupFlow
    func body(content: Content) -> some View {
        content.confirmationDialog("Delete episode files (\(flow.prompt?.size ?? ""))?", isPresented: Binding(get: { flow.prompt != nil }, set: { if !$0 { flow.prompt = nil } }), titleVisibility: .visible) {
            Button("Yes", role: .destructive) { flow.choose(nil, delete: true) }
            Button("Always yes", role: .destructive) { flow.choose(.always, delete: true) }
            Button("Always yes for this title", role: .destructive) { flow.choose(.always, delete: true, forTitle: true) }
            Button("No") { flow.choose(nil, delete: false) }
            Button("Never") { flow.choose(.never, delete: false) }
        } message: { Text("Removes cached video, downloads, episode artwork and cached subtitles. The episode stays marked as watched. You can change this in Settings → Cache & Storage.") }
        .alert("Could not remove episode files", isPresented: Binding(get: { flow.error != nil }, set: { if !$0 { flow.error = nil } })) { Button("OK") { flow.error = nil } } message: { Text(flow.error ?? "") }
    }
}
struct WatchedCleanupSettings: View {
    @AppStorage(WatchedCleanupPreferences.globalKey) private var policy = WatchedCleanupPolicy.ask.rawValue
    @State private var revision = 0
    private var rules: [(String, String, String)] {
        let defaults = UserDefaults.standard
        let rules = defaults.dictionary(forKey: WatchedCleanupPreferences.titlesKey) as? [String: String] ?? [:]
        let names = defaults.dictionary(forKey: WatchedCleanupPreferences.namesKey) as? [String: String] ?? [:]
        return rules.keys.sorted().map { ($0, names[$0] ?? $0, rules[$0] ?? "") }
    }
    var body: some View {
        Section {
            Picker("After marking watched", selection: $policy) {
                ForEach(WatchedCleanupPolicy.allCases) { Text($0.title).tag($0.rawValue) }
            }.accessibilityIdentifier("settings.watchedCleanup")
            ForEach(rules, id: \.0) { id, name, value in
                Picker(name, selection: Binding(get: { value }, set: { newValue in
                    var values = UserDefaults.standard.dictionary(forKey: WatchedCleanupPreferences.titlesKey) as? [String: String] ?? [:]
                    values[id] = newValue.isEmpty ? nil : newValue
                    UserDefaults.standard.set(values, forKey: WatchedCleanupPreferences.titlesKey); revision += 1
                })) {
                    Text("Use default").tag("")
                    ForEach(WatchedCleanupPolicy.allCases) { Text($0.title).tag($0.rawValue) }
                }
            }
        } header: { Text("Watched episode files") } footer: { Text("Choose whether manually marking an episode as watched also removes its local files. Title rules override the default.") }
        .id(revision)
    }
}

#if DEBUG
struct WatchedCleanupFixtureHost: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var flow = WatchedEpisodeCleanupFlow()
    @State private var prepared = false
    private let request: PlaybackRequest
    init() {
        let show = MediaItem(id: "watched-cleanup-fixture", providerID: "tmdb", kind: .series, title: "Cleanup Fixture")
        let request = PlaybackRequest(media: show, episode: .manual(show: show, season: 1, episode: 1))
        self.request = request
    }
    private func prepare() {
        guard !prepared else { return }; prepared = true
        let show = request.media
        WatchedCleanupPreferences().set(.ask)
        UserDefaults.standard.removeObject(forKey: WatchedCleanupPreferences.titlesKey)
        let filename = "watched-cleanup-fixture.mp4"
        try? FileManager.default.createDirectory(at: TelegramSavedDownload.directory, withIntermediateDirectories: true)
        try? Data(repeating: 1, count: 8192).write(to: TelegramSavedDownload.directory.appending(path: filename))
        let media = TelegramMedia(chatID: 0, messageID: 8881, fileID: nil, name: filename, caption: "Fixture", date: .now, size: 8192, duration: 100, mimeType: "video/mp4", thumbnailFileID: nil, kind: .video, remoteURL: nil)
        TelegramDownloads.shared.saved.removeAll { $0.matches(request) }
        TelegramDownloads.shared.saved.append(TelegramSavedDownload(media: media, filename: filename, savedAt: .now, catalogMedia: show, catalogEpisode: request.episode))
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Button("Mark as Watched") { library.markWatched(request: request); flow.offer([request]) }.disabled(!prepared)
                Text(library.isWatched(request.episode!, in: request.media) ? "Watched" : "Unwatched")
                Text(TelegramDownloads.shared.saved.contains { $0.matches(request) } ? "Files present" : "Files removed")
                NavigationLink("Cleanup settings") { CacheSettingsView() }
            }.navigationTitle("Cleanup fixture")
                .modifier(WatchedEpisodeCleanupPresenter(flow: flow))
        }.task { prepare() }
    }
}
#endif
