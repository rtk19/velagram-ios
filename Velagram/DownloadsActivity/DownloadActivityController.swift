@preconcurrency import ActivityKit
@preconcurrency import BackgroundTasks
import CryptoKit
import SwiftUI
import UIKit

struct DownloadActivityRecord {
    var item: DownloadActivityItem
    var remoteArtwork: URL?
    var localArtwork: URL?
}

/// One rich activity for the user's download batch, independent of the system's
/// continued-processing progress UI. Both finish on success, failure or cancel.
@MainActor final class DownloadActivityController {
    static let shared = DownloadActivityController()
    static let taskID = "com.refael.Velagram.downloads.batch"
    private var activity: Activity<DownloadActivityAttributes>?
    private var backgroundTask: BGTask?
    private var submitted = false
    private var legacyTask: UIBackgroundTaskIdentifier = .invalid
    private var pendingUpdate: Task<Void, Never>?
    private var artworkTasks: [String: Task<Void, Never>] = [:]
    private var known: [String: DownloadActivityItem] = [:]
    private var cancelled: Set<String> = []
    private var lastState: DownloadActivityAttributes.ContentState?
    private var defaultsObserver: NSObjectProtocol?
    private var registered = false
    private var lastPublished: TimeInterval = 0
    private var lastPublishedState: DownloadActivityAttributes.ContentState?
    private var batchGeneration = UUID()

    func register() {
        guard !registered else { return }; registered = true
        if #available(iOS 26, *) {
            _ = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskID, using: nil) { [weak self] task in
                Task { @MainActor [weak self] in self?.accept(task) }
            }
        }
        // A force-quit/relaunch cannot leave an old batch advertising live work.
        for stale in Activity<DownloadActivityAttributes>.activities {
            Task { await stale.end(nil, dismissalPolicy: .immediate) }
        }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.downloadsChanged(TelegramDownloads.shared) }
        }
    }
    func noteCancellation(_ id: String) { cancelled.insert(DownloadActivityAssets.itemID(id)) }
    func downloadsChanged(_ downloads: TelegramDownloads) {
        let records = downloads.activityRecords()
        if !records.isEmpty, activity == nil, UIApplication.shared.applicationState == .active {
            if known.isEmpty { cancelled = []; batchGeneration = UUID() }
            let state = snapshot(records, downloads: downloads)
            if ActivityAuthorizationInfo().areActivitiesEnabled {
                activity = try? Activity.request(attributes: DownloadActivityAttributes(sessionID: UUID().uuidString),
                                                 content: ActivityContent(state: state, staleDate: .now.addingTimeInterval(30), relevanceScore: 100), pushType: nil)
            }
            startBackgroundWork(downloads)
        }
        guard pendingUpdate == nil else { return }
        pendingUpdate = Task { @MainActor [weak self, weak downloads] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, let downloads else { return }
            self.pendingUpdate = nil
            await self.publish(downloads)
        }
    }
    func sceneChanged(_ phase: ScenePhase) {
        let downloads = TelegramDownloads.shared
        if phase == .active {
            downloadsChanged(downloads)
        } else if phase == .background, !downloads.activityRecords().isEmpty, backgroundTask == nil, legacyTask == .invalid {
            // Older iOS and denied/queued continued tasks get bounded completion
            // time. Expiry pauses transfers without deleting downloaded bytes.
            legacyTask = UIApplication.shared.beginBackgroundTask(withName: "Finish media downloads") { [weak self] in
                Task { @MainActor [weak self] in self?.expire() }
            }
        }
    }
    private func snapshot(_ records: [DownloadActivityRecord], downloads: TelegramDownloads) -> DownloadActivityAttributes.ContentState {
        let activeIDs = Set(records.map { $0.item.id })
        let errors = downloads.activityErrorIDs()
        for record in records {
            var item = record.item
            item.artwork = artwork(for: record)
            known[item.id] = item
        }
        for id in Set(known.keys).subtracting(activeIDs) where !errors.contains(id) && !cancelled.contains(id) {
            known[id]?.fraction = 1
            let total = known[id]?.total ?? 0
            known[id]?.received = total
        }
        let completed = known.values.filter { !activeIDs.contains($0.id) && !errors.contains($0.id) && !cancelled.contains($0.id) && $0.fraction == 1 }.count
        let theme = VelagramTheme(rawValue: UserDefaults.standard.string(forKey: "appearance.themeColor") ?? "") ?? .blue
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(theme.accent).getRed(&r, green: &g, blue: &b, alpha: &a)
        let speed = DownloadTransferProgress.combined(Array(downloads.transferProgress.values))?.speedLabel(now: ProcessInfo.processInfo.systemUptime) ?? ""
        let visible = records.prefix(2).compactMap { known[$0.item.id] }
        let state = DownloadActivityAttributes.ContentState(items: visible, activeCount: records.count, completedCount: completed,
            fraction: DownloadActivityAttributes.progress(known.values.filter { !errors.contains($0.id) && !cancelled.contains($0.id) }), speed: speed, status: "Downloading",
            red: Double(r), green: Double(g), blue: Double(b))
        lastState = state
        return state
    }
    private func publish(_ downloads: TelegramDownloads) async {
        let records = downloads.activityRecords()
        let errors = downloads.activityErrorIDs()
        if records.isEmpty {
            let success = errors.isDisjoint(with: known.keys) && cancelled.isEmpty
            guard let activity else { known = [:]; finishBackground(success: success); return }
            var state = lastState ?? snapshot([], downloads: downloads)
            let failed = !errors.isDisjoint(with: known.keys)
            state.status = failed ? "Download interrupted" : (cancelled.isEmpty ? "Downloads finished" : "Downloads stopped")
            state.activeCount = 0
            if !failed && cancelled.isEmpty {
                state.fraction = 1; state.completedCount = known.count; state.speed = ""
                for index in state.items.indices {
                    state.items[index].fraction = 1; state.items[index].received = state.items[index].total
                }
            }
            let generation = batchGeneration
            self.activity = nil; known = [:]; lastState = nil
            await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .after(.now.addingTimeInterval(90)))
            if batchGeneration == generation { finishBackground(success: success) }
            return
        }
        let state = snapshot(records, downloads: downloads)
        updateBackground(state)
        // Avoid spending ActivityKit's update budget on every TDLib packet.
        let now = ProcessInfo.processInfo.systemUptime
        if let activity, state != lastPublishedState, now - lastPublished >= 3 {
            lastPublished = now; lastPublishedState = state
            await activity.update(ActivityContent(state: state, staleDate: .now.addingTimeInterval(30), relevanceScore: 100))
        }
    }
    private func startBackgroundWork(_ downloads: TelegramDownloads) {
        guard !submitted, backgroundTask == nil else { return }
        if #available(iOS 26, *) {
            let request = BGContinuedProcessingTaskRequest(identifier: Self.taskID, title: "Velagram downloads", subtitle: "Saving your selected videos")
            request.strategy = .queue
            do { try BGTaskScheduler.shared.submit(request); submitted = true; downloads.backgroundStatus = nil }
            catch { downloads.backgroundStatus = "Background continuation is unavailable. Keep Velagram open to finish downloads." }
        } else {
            downloads.backgroundStatus = "This iOS version allows only limited background download time. Downloads remain resumable."
        }
    }
    private func accept(_ task: BGTask) {
        guard !TelegramDownloads.shared.activityRecords().isEmpty else { task.setTaskCompleted(success: true); submitted = false; return }
        backgroundTask = task
        task.expirationHandler = { [weak self] in Task { @MainActor [weak self] in self?.expire() } }
        if let state = lastState { updateBackground(state) }
        if legacyTask != .invalid { UIApplication.shared.endBackgroundTask(legacyTask); legacyTask = .invalid }
    }
    private func updateBackground(_ state: DownloadActivityAttributes.ContentState) {
        if #available(iOS 26, *), let task = backgroundTask as? BGContinuedProcessingTask {
            if let fraction = state.fraction {
                task.progress.totalUnitCount = 1_000_000
                task.progress.completedUnitCount = Int64(min(0.999999, fraction) * 1_000_000)
            } else {
                let bytes = known.values.reduce(Int64(0)) { $0 + $1.received }
                task.progress.totalUnitCount = max(bytes + 1_048_576, task.progress.totalUnitCount)
                task.progress.completedUnitCount = bytes
            }
            task.updateTitle(state.activeCount == 1 ? state.items.first?.title ?? "Velagram download" : "\(state.activeCount) downloads",
                             subtitle: state.items.first?.detail ?? "Saving videos for offline playback")
        }
    }
    private func finishBackground(success: Bool) {
        if let task = backgroundTask {
            backgroundTask = nil
            if #available(iOS 26, *), let continued = task as? BGContinuedProcessingTask, success { continued.progress.completedUnitCount = continued.progress.totalUnitCount }
            task.setTaskCompleted(success: success)
        } else if submitted { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID) }
        submitted = false
        if legacyTask != .invalid { UIApplication.shared.endBackgroundTask(legacyTask); legacyTask = .invalid }
    }
    private func expire() {
        TelegramDownloads.shared.backgroundStatus = "Background time ended. Reopen Velagram to resume remaining downloads."
        TelegramDownloads.shared.pauseOfflineTransfers()
        let ending = activity
        activity = nil
        var state = lastState
        state?.status = "Downloads paused"; state?.activeCount = 0
        Task { @MainActor in
            if let ending, let state { await ending.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .after(.now.addingTimeInterval(90))) }
            finishBackground(success: false)
        }
    }
    func removeArtwork(itemIDs: Set<String>) {
        for id in itemIDs {
            artworkTasks[id]?.cancel(); artworkTasks[id] = nil
            if let url = DownloadActivityAssets.url(DownloadActivityAssets.artworkFilename(id)) { try? FileManager.default.removeItem(at: url) }
        }
    }
    private func artwork(for record: DownloadActivityRecord) -> String? {
        let filename = DownloadActivityAssets.artworkFilename(record.item.id)
        guard let url = DownloadActivityAssets.url(filename) else { return nil }
        if FileManager.default.fileExists(atPath: url.path) { return filename }
        guard artworkTasks[record.item.id] == nil, record.localArtwork != nil || record.remoteArtwork != nil else { return nil }
        artworkTasks[record.item.id] = Task { @MainActor [weak self] in
            defer { self?.artworkTasks[record.item.id] = nil }
            do {
                let data: Data
                if let local = record.localArtwork { data = try Data(contentsOf: local) }
                else if let remote = record.remoteArtwork {
                    let response = try await URLSession.shared.data(from: remote)
                    guard (response.1 as? HTTPURLResponse)?.statusCode == 200 else { return }; data = response.0
                } else { return }
                guard data.count < 10_000_000, let image = UIImage(data: data) else { return }
                let renderer = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 128))
                let scale = max(96 / image.size.width, 128 / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                let thumbnail = renderer.image { _ in image.draw(in: CGRect(x: (96 - size.width) / 2, y: (128 - size.height) / 2, width: size.width, height: size.height)) }
                guard let jpeg = thumbnail.jpegData(compressionQuality: 0.8) else { return }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Task.checkCancellation()
                try jpeg.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
                self?.downloadsChanged(TelegramDownloads.shared)
            } catch { /* A symbolic cover keeps the download usable. */ }
        }
        return nil
    }
}

#if DEBUG
struct DownloadActivityPreviewHost: View {
    @State private var activity: Activity<DownloadActivityAttributes>?
    @State private var status = "Ready"
    private var state: DownloadActivityAttributes.ContentState {
        .init(items: [
            .init(id: "episode", title: "אדון המסתורין", detail: "Season 1 · Episode 4", received: 680, total: 1000, fraction: 0.68, artwork: nil),
            .init(id: "movie", title: "Dune: Part Two", detail: "Movie · 2024", received: 340, total: 1000, fraction: 0.34, artwork: nil)
        ], activeCount: 3, completedCount: 1, fraction: 0.51, speed: "8.4 MB/s", status: "Downloading", red: 0.22, green: 0.48, blue: 1)
    }
    var body: some View {
        VStack(spacing: 24) {
            Text("Download activity preview").font(.title2.bold())
            DownloadActivityCard(state: state).accessibilityElement(children: .contain).accessibilityIdentifier("activity.preview.card").background(Color(red: 0.055, green: 0.065, blue: 0.085), in: RoundedRectangle(cornerRadius: 24))
            Button("Start Live Activity") {
                do {
                    activity = try Activity.request(attributes: DownloadActivityAttributes(sessionID: "preview"),
                                                    content: ActivityContent(state: state, staleDate: .now.addingTimeInterval(60)), pushType: nil)
                    status = "Live Activity active"
                } catch { status = error.localizedDescription }
            }.buttonStyle(.borderedProminent)
            Button("End Live Activity") {
                status = "Ending Live Activity"
                Task {
                    var final = state; final.activeCount = 0; final.fraction = 1; final.status = "Downloads finished"
                    if let activity { await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .immediate) }
                    activity = nil; status = "Live Activity ended"
                }
            }.buttonStyle(.bordered)
            Text(status).accessibilityIdentifier("activity.preview.status")
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black).preferredColorScheme(.dark)
    }
}
#endif
