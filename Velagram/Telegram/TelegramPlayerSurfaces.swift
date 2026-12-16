import SwiftUI
import AVKit
import MediaPlayer
import VLCKit

/// VLC's synchronous stop can wait for its video output to finish work on the
/// main thread. Retain the player and drawable until that work has completed.
final class VLCPlayerRetirement: @unchecked Sendable {
    let player: VLCMediaPlayer
    init(_ player: VLCMediaPlayer) { self.player = player }
    func stop() async {
        await Task.detached(priority: .userInitiated) { self.player.stop() }.value
    }
}

/// Native objects and engine commands share the main actor. Blocking shutdown
/// runs through the lifetime barrier; callers never transfer a live drawable to a worker.
@MainActor @Observable final class PlayerEngineAdapter {
    var player = VLCMediaPlayer() {
        didSet { Self.configureClock(player) }
    }
    init() { Self.configureClock(player) }
    private static func configureClock(_ player: VLCMediaPlayer) {
        // VLC otherwise publishes clock anchors at 500 ms and interpolates its
        // exposed time at 1 Hz. After a rate change that can extrapolate the old
        // rate until a fresh anchor arrives. Keep the engine clock responsive;
        // PlayerPlaybackClock still coalesces visible elapsed labels to 1 Hz.
        player.minimalTimePeriod = 100_000
        player.timeChangeUpdateInterval = 0.1
    }
    let nativePlayer = AVPlayer()
    let clock = PlayerPlaybackClock()
    func applyRate(_ rate: Float) {
        if (player.state == .playing || player.state == .paused), abs(player.rate - rate) > 0.001 {
            player.rate = rate
        }
    }
}

/// AVAudioSession activation can block. Serialize it away from touch handling and
/// keep an ownership token so a retired session cannot deactivate its successor.
actor PlaybackAudioSession {
    static let shared = PlaybackAudioSession()
    private var owner: UUID?
    func activate(owner: UUID) throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .moviePlayback, options: [])
        try audio.setActive(true)
        self.owner = owner
    }
    func deactivate(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// A process-wide engine handoff barrier, with a bounded lifetime per retirement.
/// New sessions wait asynchronously; dismissal never waits on VLC's blocking stop.
@MainActor enum VLCSessionLifetime {
    private static var tail: Task<Void, Never>?
    private static var revision = 0
    static func retire(_ player: VLCMediaPlayer) -> Task<Void, Never> {
        revision &+= 1
        player.delegate = nil
        let retirement = VLCPlayerRetirement(player)
        let previous = tail
        let task = Task {
            await previous?.value
            await retirement.stop()
            // VLCKit 4 can return before its queued state notification is delivered.
            // Yield the main actor until the engine reaches a terminal state; retaining
            // the drawable through this phase is essential for VideoToolbox teardown.
            while [.opening, .playing, .paused, .stopping].contains(retirement.player.state) || retirement.player.isPlaying {
                try? await Task.sleep(for: .milliseconds(20))
            }
            retirement.player.drawable = nil
            retirement.player.media = nil
        }
        tail = task
        return task
    }
    static func waitUntilRetired() async {
        while let current = tail {
            let observed = revision
            await current.value
            if observed == revision { return }
        }
    }
}

/// AVKit owns the native controls and its Picture in Picture transition.
@MainActor final class TelegramPlaybackController: PlayerControlsTrackingController, @preconcurrency AVPlayerViewControllerDelegate {
    weak var session: TelegramPlayerSession?
    func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool { false }
    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) { session?.nativePiPChanged(true) }
    func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) { session?.nativePiPChanged(true) }
    func playerViewControllerWillStopPictureInPicture(_ playerViewController: AVPlayerViewController) { session?.nativePiPChanged(true) }
    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) { session?.nativePiPChanged(false) }
    func playerViewController(_ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) { session?.nativePiPChanged(false) }
    func playerViewController(_ playerViewController: AVPlayerViewController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(viewIfLoaded?.window != nil)
    }
}

struct TelegramNativePlayerController: UIViewControllerRepresentable {
    let session: TelegramPlayerSession
    let onDoubleTap: (CGFloat) -> Void
    let onHold: (Bool) -> Void
    let onTap: () -> Void
    var onHoldDrag: (CGFloat) -> Void = { _ in }
    var onHoldSwipe: () -> Void = {}
    var onLevelChange: (PlayerGestureLevel, CGFloat, Bool) -> Void = { _, _, _ in }
    var canAdjustLevels = true
    var onManualVideoTap: ((Bool) -> Void)? = nil
    var onControlsVisibilityChange: ((Bool) -> Void)? = nil
    func makeCoordinator() -> PlayerGestureCoordinator { PlayerGestureCoordinator() }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = session.nativeControls()
        controller.onControlsVisibilityChange = onControlsVisibilityChange
        controller.onManualVideoTap = onManualVideoTap
        context.coordinator.install(in: controller.view, singleTap: false)
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if let controls = controller as? PlayerControlsTrackingController {
            controls.onControlsVisibilityChange = onControlsVisibilityChange
            controls.onManualVideoTap = onManualVideoTap
        }
        if !session.isClosed, controller.player !== session.nativePlayer { controller.player = session.nativePlayer }
        let gravity: AVLayerVideoGravity = session.fitToFill ? .resizeAspectFill : .resizeAspect
        if controller.videoGravity != gravity { controller.videoGravity = gravity }
        context.coordinator.excludesTouch = { point, view in
            point.x >= view.bounds.width - view.safeAreaInsets.right - 72 && abs(point.y - view.bounds.midY) <= 32
        }
        context.coordinator.levelBounds = { [weak controller] view in
            guard view.bounds.height > view.bounds.width, !session.fitToFill else { return view.bounds }
            if let bounds = controller?.videoBounds, bounds.width > 0, bounds.height > 0 { return bounds }
            return PlayerGestureRegion.frame(viewport: view.bounds.size, video: session.nativePlayer.currentItem?.presentationSize ?? .zero)
        }
        context.coordinator.onTap = onTap
        context.coordinator.onDoubleTap = onDoubleTap; context.coordinator.onHold = onHold
        context.coordinator.onZoom = { session.fitToFill = $0 }
        context.coordinator.onHoldDrag = onHoldDrag; context.coordinator.onHoldSwipe = onHoldSwipe
        context.coordinator.onLevelChange = onLevelChange; context.coordinator.canAdjustLevels = canAdjustLevels
    }
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: PlayerGestureCoordinator) {
        coordinator.remove()
        (controller as? PlayerControlsTrackingController)?.stopVisibilityTracking()
        // Only explicit session teardown clears media, including while in PiP.
    }
}
struct PlayerAirPlayButton: UIViewRepresentable {
    var video = true
    let onPresent: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView(); view.tintColor = .white; view.activeTintColor = .systemBlue
        view.prioritizesVideoDevices = video; view.delegate = context.coordinator; return view
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) { context.coordinator.onPresent = onPresent; view.prioritizesVideoDevices = video; view.accessibilityLabel = video ? "AirPlay video" : "AirPlay audio" }
    @MainActor final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onPresent: () -> Void = {}
        nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) { Task { @MainActor [weak self] in self?.onPresent() } }
    }
}
struct PlayerVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 120, height: 30))
        view.tintColor = .white
        return view
    }
    func updateUIView(_ view: MPVolumeView, context: Context) {}
}

final class PiPClock: @unchecked Sendable {
    private let lock = NSLock()
    private var state: (Double, Double, Bool) = (0, 0, false)
    func update(position: Double, duration: Double, playing: Bool) { lock.withLock { state = (position, duration, playing) } }
    func read() -> (Double, Double, Bool) { lock.withLock { state } }
}
@MainActor final class VLCPiPMediaController: NSObject, VLCPictureInPictureMediaControlling {
    weak var session: TelegramPlayerSession?
    nonisolated let clock = PiPClock()
    nonisolated func play() { Task { @MainActor [weak self] in self?.session?.play() } }
    nonisolated func pause() { Task { @MainActor [weak self] in self?.session?.pause() } }
    nonisolated func seek(by offset: Int64, completion: @escaping () -> Void) {
        let done = PiPSeekCompletion(completion)
        Task { @MainActor [weak self] in guard let session = self?.session else { done.finish(); return }; session.seek(session.position + Double(offset) / 1000); done.finish() }
    }
    nonisolated func mediaLength() -> Int64 { Int64(clock.read().1 * 1000) }
    nonisolated func mediaTime() -> Int64 { Int64(clock.read().0 * 1000) }
    nonisolated func isMediaSeekable() -> Bool { clock.read().1 > 0 }
    nonisolated func isMediaPlaying() -> Bool { clock.read().2 }
}
final class PiPWindowReference: @unchecked Sendable {
    let value: any VLCPictureInPictureWindowControlling
    init(_ value: any VLCPictureInPictureWindowControlling) { self.value = value }
}
@MainActor final class VLCVideoCanvas: UIView, VLCPictureInPictureDrawable {
    nonisolated let controller: VLCPiPMediaController
    override init(frame: CGRect) { controller = VLCPiPMediaController(); super.init(frame: frame) }
    required init?(coder: NSCoder) { controller = VLCPiPMediaController(); super.init(coder: coder) }
    nonisolated func mediaController() -> any VLCPictureInPictureMediaControlling { controller }
    nonisolated func pictureInPictureReady() -> (((any VLCPictureInPictureWindowControlling)?) -> Void)? {
        { [weak controller] pip in
            guard let pip else { return }; let reference = PiPWindowReference(pip)
            Task { @MainActor [weak controller] in controller?.session?.pipController = reference.value }
        }
    }
}
struct TelegramVideoSurface: UIViewRepresentable {
    let session: TelegramPlayerSession
    func makeUIView(context: Context) -> UIView {
        let view: UIView
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let canvas = VLCVideoCanvas(); canvas.controller.session = session; session.pipAdapter = canvas.controller; view = canvas
        } else { view = UIView() }
        view.backgroundColor = .black; session.player.drawable = view; return view
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator {
        weak var player: VLCMediaPlayer?
        var fill: Bool?
    }
    func updateUIView(_ view: UIView, context: Context) {
        guard !session.isClosed else { return }
        guard context.coordinator.player !== session.player || context.coordinator.fill != session.fitToFill else { return }
        context.coordinator.player = session.player; context.coordinator.fill = session.fitToFill
        if session.player.drawable as? UIView !== view { session.player.drawable = view }
        session.player.videoFitMode = session.fitToFill ? .larger : .smaller
    }
}

final class PiPSeekCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (() -> Void)?
    init(_ callback: @escaping () -> Void) { self.callback = callback }
    func finish() { let action = lock.withLock { let value = callback; callback = nil; return value }; action?() }
}
@MainActor final class VLCPlaybackEvents: NSObject, VLCMediaPlayerDelegate {
    weak var session: TelegramPlayerSession?
    nonisolated func mediaPlayerStateChanged(_ state: VLCMediaPlayerState) {
        Task { @MainActor [weak self] in self?.session?.engineStateDidChange(state) }
    }
    nonisolated func mediaPlayerRateChanged(_ rate: Float) {
        let observed = ProcessInfo.processInfo.systemUptime
        Task { @MainActor [weak self] in self?.session?.rateDidChange(rate, at: observed) }
    }
    nonisolated func mediaPlayerBufferingChanged(_ progress: Float) { Task { @MainActor [weak self] in self?.session?.bufferingDidChange(progress < 1) } }
}

/// Vela's original skip control, shared across the native and VLC playback paths.
enum PlayerOverlayMotion {
    static func animation(reduceMotion: Bool) -> Animation {
        .easeInOut(duration: reduceMotion ? 0.14 : 0.22)
    }
    static func transition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)).combined(with: .offset(y: 5))
    }
}
struct PlayerPromptVisibility: ViewModifier {
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.opacity(visible ? 1 : 0)
            .scaleEffect(visible || reduceMotion ? 1 : 0.98, anchor: .bottomTrailing)
            .offset(y: visible || reduceMotion ? 0 : 5)
            .animation(PlayerOverlayMotion.animation(reduceMotion: reduceMotion), value: visible)
            .allowsHitTesting(visible).accessibilityHidden(!visible)
    }
}
struct PlayerOverlayEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.transition(PlayerOverlayMotion.transition(reduceMotion: reduceMotion))
    }
}

struct AutoIntroSkipSettings: View {
    @AppStorage(AutoIntroSkip.key) private var mode = AutoIntroSkip.off.rawValue
    var body: some View {
        Picker("Automatically skip intro", selection: $mode) {
            ForEach(AutoIntroSkip.allCases) { Text($0.title).tag($0.rawValue) }
        }.accessibilityIdentifier("settings.autoIntroSkip")
    }
}
struct PlaybackEpisodeActionButton: View {
    let title: String
    var segment: PlaybackSkipSegment? = nil
    var position: () -> Double = { 0 }
    var isPlaybackActive: () -> Bool = { false }
    let action: () -> Void
    @AppStorage(AutoIntroSkip.key) private var autoSkipMode = AutoIntroSkip.off.rawValue
    @State private var countdown = IntroSkipCountdown()
    @State private var committed = false
    var body: some View {
        Button { committed = true; action() } label: {
            HStack(spacing: 9) {
                Text(title).font(.subheadline.weight(.semibold))
                Image(systemName: "forward.end.fill").font(.caption.weight(.bold))
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 17).frame(minHeight: 44)
            .background {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Color.white
                        Color.black.opacity(0.14).frame(width: geometry.size.width * countdown.progress)
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        }.buttonStyle(.plain).accessibilityLabel(title)
        .modifier(PlayerOverlayEntrance())
        .task(id: (segment?.id ?? "") + autoSkipMode) {
            countdown = IntroSkipCountdown(); committed = false
            guard let segment, segment.kind == .intro,
                  let mode = AutoIntroSkip(rawValue: autoSkipMode), mode != .off else { return }
            while !Task.isCancelled, !committed {
                if countdown.advance(segment: segment, mode: mode, position: position(), playing: isPlaybackActive(), uptime: ProcessInfo.processInfo.systemUptime) {
                    committed = true; action(); return
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }
}
