import SwiftUI
import UIKit
import MediaPlayer
import os

@MainActor final class PlayerGestureCoordinator: NSObject, UIGestureRecognizerDelegate {
    var onTap: () -> Void = {}
    var onDoubleTap: (CGFloat) -> Void = { _ in }
    var onHold: (Bool) -> Void = { _ in }
    var onHoldDrag: (CGFloat) -> Void = { _ in }
    var onHoldSwipe: () -> Void = {}
    private var holdOrigin: CGPoint?
    private var holdSwipeCommitted = false
    var onLevelChange: (PlayerGestureLevel, CGFloat, Bool) -> Void = { _, _, _ in }
    var canAdjustLevels = true
    var levelBounds: ((UIView) -> CGRect)?
    private var levelTarget: PlayerGestureLevel?
    private var levelHeight: CGFloat = 0
    var onZoom: (Bool) -> Void = { _ in }
    var excludesTouch: ((CGPoint, UIView) -> Bool)?
    private var lastTap: (time: TimeInterval, point: CGPoint)?
    private var installed: [UIGestureRecognizer] = []
    func install(in view: UIView, singleTap: Bool) {
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped)); double.numberOfTapsRequired = 2
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held)); hold.minimumPressDuration = 0.18
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(levelPanned)); pan.maximumNumberOfTouches = 1
        installed = singleTap ? [hold, pinch, pan] : [double, hold, pinch, pan]
        if singleTap {
            let single = UITapGestureRecognizer(target: self, action: #selector(tapped)); installed.append(single)
        }
        for gesture in installed { gesture.delegate = self; gesture.cancelsTouchesInView = false; view.addGestureRecognizer(gesture) }
    }
    func remove() { if let target = levelTarget { onLevelChange(target, 0, false) }; levelTarget = nil; onHold(false); for gesture in installed { gesture.view?.removeGestureRecognizer(gesture) }; installed = []; lastTap = nil }
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard let view = gesture.view else { return }
        handleTap(at: gesture.location(in: view), time: ProcessInfo.processInfo.systemUptime, width: view.bounds.width)
    }
    // Each tap is delivered immediately; the second tap resolves the skip zone.
    // Suppress only the second overlay toggle, never defer the first response.
    func handleTap(at point: CGPoint, time: TimeInterval, width: CGFloat = 1) {
        if let previous = lastTap, time - previous.time < 0.4,
           hypot(point.x - previous.point.x, point.y - previous.point.y) < 44 {
            lastTap = nil
            if width > 0 { onDoubleTap(point.x / width) }
            return
        }
        lastTap = (time, point)
        os_signpost(.event, log: PlayerInteractionTrace.log, name: "Overlay tap received")
        onTap()
    }
    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        guard let view = gesture.view, view.bounds.width > 0 else { return }
        onDoubleTap(gesture.location(in: view).x / view.bounds.width)
    }
    @objc private func held(_ gesture: UILongPressGestureRecognizer) {
        handleHold(state: gesture.state, at: gesture.location(in: gesture.view))
    }
    func handleHold(state: UIGestureRecognizer.State, at point: CGPoint) {
        switch state {
        case .began:
            lastTap = nil
            holdOrigin = point
            holdSwipeCommitted = false
            onHold(true)
        case .changed:
            guard let origin = holdOrigin, !holdSwipeCommitted else { return }
            let down = point.y - origin.y
            let progress = abs(point.x - origin.x) < max(44, down) ? min(1, max(0, down / 72)) : 0
            onHoldDrag(progress)
            if progress >= 1 { holdSwipeCommitted = true; onHoldSwipe() }
        case .ended, .cancelled, .failed:
            holdOrigin = nil
            onHoldDrag(0)
            onHold(false)
        default: break
        }
    }
    @objc private func levelPanned(_ gesture: UIPanGestureRecognizer) {
        guard let view = gesture.view else { return }
        if gesture.state == .began {
            lastTap = nil
            let bounds = levelBounds?(view) ?? view.bounds
            levelHeight = bounds.height
            let point = gesture.location(in: view)
            levelTarget = PlayerGestureLevel.target(at: point, size: view.bounds.size)
        }
        guard let target = levelTarget else { return }
        let active = gesture.state == .began || gesture.state == .changed
        onLevelChange(target, PlayerGestureRegion.delta(translation: gesture.translation(in: view).y, height: levelHeight), active)
        if !active { levelTarget = nil }
    }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = pan.view else { return true }
        guard canAdjustLevels, holdOrigin == nil, !UIAccessibility.isVoiceOverRunning else { return false }
        let point = pan.location(in: view), velocity = pan.velocity(in: view)
        let bounds = levelBounds?(view) ?? view.bounds
        let portraitVideo = view.bounds.height > view.bounds.width && bounds.height < view.bounds.height
        return abs(velocity.y) > abs(velocity.x) * 1.3
            && (portraitVideo || (point.y > view.safeAreaInsets.top + 48 && point.y < view.bounds.height - view.safeAreaInsets.bottom - 100))
            && PlayerGestureLevel.target(at: point, size: view.bounds.size) != nil
    }
    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) { if gesture.state == .ended { onZoom(gesture.scale > 1) } }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIPanGestureRecognizer || otherGestureRecognizer is UIPanGestureRecognizer { return false }
        return (gestureRecognizer as? UITapGestureRecognizer)?.numberOfTapsRequired == 1
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let view = gestureRecognizer.view, excludesTouch?(touch.location(in: view), view) == true { return false }
        var view = touch.view
        while let current = view {
            if current is UIControl { return false }; view = current.superview
        }
        return true
    }
}
struct PlayerGestureSurface: UIViewRepresentable {
    let onTap: () -> Void
    let onDoubleTap: (CGFloat) -> Void
    let onHold: (Bool) -> Void
    let onZoom: (Bool) -> Void
    var onHoldDrag: (CGFloat) -> Void = { _ in }
    var onHoldSwipe: () -> Void = {}
    var onLevelChange: (PlayerGestureLevel, CGFloat, Bool) -> Void = { _, _, _ in }
    var canAdjustLevels = true
    var levelRegion: CGRect? = nil
    func makeCoordinator() -> PlayerGestureCoordinator { PlayerGestureCoordinator() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.backgroundColor = .clear; context.coordinator.install(in: view, singleTap: true); return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.onTap = onTap; context.coordinator.onDoubleTap = onDoubleTap
        context.coordinator.onHold = onHold; context.coordinator.onZoom = onZoom
        context.coordinator.onHoldDrag = onHoldDrag; context.coordinator.onHoldSwipe = onHoldSwipe
        context.coordinator.onLevelChange = onLevelChange; context.coordinator.canAdjustLevels = canAdjustLevels
        context.coordinator.levelBounds = { view in levelRegion ?? view.bounds }
    }
    static func dismantleUIView(_ view: UIView, coordinator: PlayerGestureCoordinator) { coordinator.remove() }
}

@MainActor enum PlayerGestureRateState {
    private static var players: Set<ObjectIdentifier> = []
    static func set(_ player: AnyObject, active: Bool) { if active { players.insert(ObjectIdentifier(player)) } else { players.remove(ObjectIdentifier(player)) } }
    static func isActive(_ player: AnyObject) -> Bool { players.contains(ObjectIdentifier(player)) }
}

@MainActor enum PlaybackGesturePreferences {
    static let skipIntervalKey = "player.doubleTapSkipSeconds"
    static func skipInterval(defaults: UserDefaults = .standard) -> Double {
        let value = defaults.object(forKey: skipIntervalKey) as? Double ?? 15
        guard value.isFinite else { return 15 }
        return min(60, max(5, (value / 5).rounded() * 5))
    }
}

struct DoubleTapSkipSettings: View {
    @AppStorage(PlaybackGesturePreferences.skipIntervalKey) private var seconds = 15.0
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Double-tap skip", value: seconds == 60 ? "1 minute" : "\(Int(seconds)) seconds")
            Slider(value: $seconds, in: 5...60, step: 5) {
                Text("Double-tap skip interval")
            } minimumValueLabel: { Text("5s") } maximumValueLabel: { Text("1m") }
                .accessibilityIdentifier("settings.doubleTapSkip")
            Text("Double-tap either side of the video to seek by this amount.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Pair tap and visibility events with Animation Hitches on a Release device trace.
enum PlayerInteractionTrace {
    static let log = OSLog(subsystem: "com.refael.Velagram", category: "PlayerInteraction")
}

/// A single glass disc with a finger-driven progress ring.
struct PlayerSpeedLockIndicator: View {
    let progress: CGFloat
    let speed: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        disc
            .overlay {
                Circle().inset(by: 3)
                    .trim(from: 0, to: min(1, max(0, progress)))
                    .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .accessibilityLabel("Playback speed \(speed) times")
            .accessibilityIdentifier("player.speedLock")
    }
    private var label: some View {
        Text("x\(speed)")
            .font(.system(size: 20, weight: .medium, design: .rounded))
            .monospacedDigit()
            .contentTransition(.numericText(value: Double(speed)))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: speed)
            .foregroundStyle(.white)
            .frame(width: 58, height: 58)
    }
    @ViewBuilder private var disc: some View {
        if #available(iOS 26, *) {
            label.glassEffect(.regular, in: Circle())
        } else {
            label.background(.ultraThinMaterial, in: Circle())
        }
    }
}


enum PlayerGestureRegion {
    static func frame(viewport: CGSize, video: CGSize, fill: Bool = false) -> CGRect {
        guard viewport.height > viewport.width, !fill else { return CGRect(origin: .zero, size: viewport) }
        let content = video.width > 0 && video.height > 0 ? video : CGSize(width: 16, height: 9)
        let scale = min(viewport.width / content.width, viewport.height / content.height)
        let size = CGSize(width: content.width * scale, height: content.height * scale)
        return CGRect(x: (viewport.width - size.width) / 2, y: (viewport.height - size.height) / 2, width: size.width, height: size.height)
    }
    static func delta(translation: CGFloat, height: CGFloat) -> CGFloat { -translation / max(1, height * 0.6) }
}

enum PlayerGestureLevel: Equatable {
    case brightness, volume
    static func target(at point: CGPoint, size: CGSize) -> Self? {
        guard size.width > 0, point.x > 24, point.x < size.width - 24 else { return nil }
        if point.x < size.width * 0.4 { return .brightness }
        if point.x > size.width * 0.6 { return .volume }
        return nil
    }
    static func adjusted(_ initial: CGFloat, delta: CGFloat) -> CGFloat { min(1, max(0, initial + delta)) }
}

@MainActor @Observable final class PlayerGestureLevels {
    private(set) var level: PlayerGestureLevel?
    private(set) var value: CGFloat = 0
    private(set) var adjusting = false
    var visible = false
    @ObservationIgnored let volumeView = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 120, height: 30))
    @ObservationIgnored private var initial: CGFloat = 0
    @ObservationIgnored private weak var brightnessScreen: UIScreen?
    @ObservationIgnored private var previousBrightness: CGFloat?
    @ObservationIgnored private var lastBrightness: CGFloat?
    func adjust(_ target: PlayerGestureLevel, delta: CGFloat) {
        let screen = volumeView.window?.windowScene?.screen
        let slider = volumeView.subviews.compactMap { $0 as? UISlider }.first
        if !adjusting {
            if target == .brightness {
                guard let screen else { return }
                brightnessScreen = screen
                if previousBrightness == nil { previousBrightness = screen.brightness }
                initial = screen.brightness
            } else {
                guard slider != nil else { return }
                initial = CGFloat(AVAudioSession.sharedInstance().outputVolume)
            }
            level = target; adjusting = true
            UISelectionFeedbackGenerator().selectionChanged()
        }
        value = PlayerGestureLevel.adjusted(initial, delta: delta)
        if target == .brightness { screen?.brightness = value; lastBrightness = value }
        else { slider?.setValue(Float(value), animated: false); slider?.sendActions(for: .valueChanged) }
        visible = true
    }
    func end() { adjusting = false }
    func restoreBrightness() {
        end(); visible = false
        if let previousBrightness, let lastBrightness, let brightnessScreen,
           abs(brightnessScreen.brightness - lastBrightness) < 0.01 { brightnessScreen.brightness = previousBrightness }
        previousBrightness = nil; lastBrightness = nil; brightnessScreen = nil
    }
}
struct PlayerVolumeGestureBridge: UIViewRepresentable {
    let levels: PlayerGestureLevels
    func makeUIView(context: Context) -> MPVolumeView { levels.volumeView }
    func updateUIView(_ view: MPVolumeView, context: Context) {}
}
struct PlayerLevelIndicator: View {
    let level: PlayerGestureLevel
    let value: CGFloat
    var body: some View {
        content
            .accessibilityLabel(level == .volume ? "Volume" : "Brightness")
            .accessibilityValue("\(Int(value * 100)) percent")
            .accessibilityIdentifier("player.levelIndicator")
    }
    private var label: some View {
        VStack(spacing: 12) {
            Image(systemName: level == .brightness ? "sun.max.fill" : (value == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill"))
                .font(.system(size: 17, weight: .medium))
            ZStack(alignment: .bottom) {
                Capsule().fill(.white.opacity(0.18))
                Capsule().fill(.white.opacity(0.9)).frame(height: 82 * value)
            }.frame(width: 4, height: 82).clipShape(Capsule())
        }.foregroundStyle(.white).padding(.vertical, 18).frame(width: 48)
    }
    @ViewBuilder private var content: some View {
        if #available(iOS 26, *) { label.glassEffect(.regular, in: Capsule()) }
        else { label.background(.ultraThinMaterial, in: Capsule()) }
    }
}
