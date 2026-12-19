import SwiftUI
import UIKit
import MediaPlayer
import AVFoundation

/// Brightness (left) / volume (right) vertical-swipe adjustment for the player.
/// Zones: outer 1/5 strips in both orientations (the middle keeps episode paging),
/// always excluding the edge-back strip. Brightness is restored when the player goes away.
enum AdjustSide { case brightness, volume }

@MainActor
final class PlayerAdjuster: ObservableObject {
    @Published var hud: (side: AdjustSide, value: Double)?
    /// The hidden MPVolumeView swallows the system volume HUD while mounted,
    /// so it is mounted ONLY during a volume swipe (1.0.44, user request):
    /// hardware volume buttons show the system HUD, the swipe adjusts the
    /// same system volume and shows the in-app HUD with the same percentage.
    /// Player gain stays 1.0 (AVPlayer volume / MPV volume=100) — one volume.
    @Published var volumeBridgeMounted = false
    private var adjustingVolume = false
    private var pendingVolume: Float?
    private var unmountTask: Task<Void, Never>?

    /// Slider became available after mount: apply any gesture value queued
    /// while the bridge was still attaching.
    func sliderBound() {
        if let v = pendingVolume { pendingVolume = nil; applySystemVolume(v) }
    }
    private var originalBrightness: CGFloat?
    private var startValue: Double = 0
    private var lastAppliedVolume: Double = -1
    private var hideTask: Task<Void, Never>?
    /// Hidden MPVolumeView & its internal UISlider — the sanctioned iOS way to adjust system hardware volume.
    weak var volumeView: MPVolumeView?
    weak var volumeSlider: UISlider?

    /// Outer 20% strips in both orientations (preserving middle 60% for episode swiping).
    static func zone(x: CGFloat, width: CGFloat, landscape: Bool, edge: CGFloat) -> AdjustSide? {
        guard width > 0, x >= edge, x <= width - 8 else { return nil }
        _ = landscape
        if x < width * 0.20 { return .brightness }
        if x > width * 0.80 { return .volume }
        return nil
    }

    nonisolated static func findSlider(in root: UIView) -> UISlider? {
        if let s = root as? UISlider { return s }
        for sub in root.subviews {
            if let found = findSlider(in: sub) { return found }
        }
        return nil
    }

    private func resolveSlider() -> UISlider? {
        if let s = volumeSlider { return s }
        if let v = volumeView {
            v.layoutIfNeeded()
            if let s = Self.findSlider(in: v) {
                volumeSlider = s
                return s
            }
        }
        return nil
    }

    func begin(_ side: AdjustSide) {
        hideTask?.cancel()
        switch side {
        case .brightness:
            if originalBrightness == nil { originalBrightness = UIScreen.main.brightness }
            startValue = Double(UIScreen.main.brightness)
        case .volume:
            adjustingVolume = true
            unmountTask?.cancel()
            volumeBridgeMounted = true
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(true)
            let sysVol = Double(session.outputVolume)
            let slider = resolveSlider()
            if sysVol >= 0, sysVol <= 1 {
                startValue = sysVol
                slider?.setValue(Float(sysVol), animated: false)
            } else {
                startValue = Double(slider?.value ?? 0.5)
            }
            lastAppliedVolume = startValue
        }
        hud = (side, startValue)
    }

    /// `fraction` = total vertical travel / usable height (up = positive).
    func change(_ side: AdjustSide, fraction: Double) {
        let v = min(1, max(0, startValue + fraction))
        switch side {
        case .brightness:
            UIScreen.main.brightness = CGFloat(v)
        case .volume:
            if abs(v - lastAppliedVolume) >= 0.008 || v == 0 || v == 1 {
                lastAppliedVolume = v
                applySystemVolume(Float(v))
            }
        }
        hud = (side, v)
    }

    func end() {
        if let current = hud, current.side == .volume {
            applySystemVolume(Float(current.value))
        }
        adjustingVolume = false
        // Unmount shortly after the gesture so hardware keys get the system
        // HUD again; keep it long enough for the final value to land.
        unmountTask?.cancel()
        unmountTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, !self.adjustingVolume else { return }
            self.volumeBridgeMounted = false
            self.volumeView = nil
            self.volumeSlider = nil
        }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            withAnimation(DS.motion(DS.continuityDrawer, reduce: UIAccessibility.isReduceMotionEnabled)) { hud = nil }
        }
    }

    private func applySystemVolume(_ v: Float) {
        guard let slider = resolveSlider() else { pendingVolume = v; return }
        slider.setValue(v, animated: false)
        slider.sendActions(for: .valueChanged)
        slider.sendActions(for: .touchUpInside)
    }

    func restoreBrightness() {
        if let b = originalBrightness { UIScreen.main.brightness = b }
        originalBrightness = nil
    }
}

/// Off-screen full-size MPVolumeView container: iOS 16–26 requires a real non-trivial frame attached to a window
/// before `MPVolumeSlider` binds to `AVSystemController` (1×1 or hidden frames silently ignore volume writes).
struct HiddenVolumeView: UIViewRepresentable {
    let adjuster: PlayerAdjuster

    func makeUIView(context: Context) -> VolumeBridgeContainer {
        let container = VolumeBridgeContainer(adjuster: adjuster)
        return container
    }

    func updateUIView(_ uiView: VolumeBridgeContainer, context: Context) {
        uiView.bindSliderIfNeeded()
    }

    final class VolumeBridgeContainer: UIView {
        private let volumeView = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 160, height: 36))
        private weak var adjuster: PlayerAdjuster?

        init(adjuster: PlayerAdjuster) {
            self.adjuster = adjuster
            super.init(frame: CGRect(x: 0, y: 0, width: 160, height: 36))
            isUserInteractionEnabled = false
            alpha = 0.01
            volumeView.showsVolumeSlider = true
            volumeView.isUserInteractionEnabled = false
            addSubview(volumeView)
            adjuster.volumeView = volumeView
            bindSliderIfNeeded()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.bindSliderIfNeeded() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            volumeView.frame = bounds.isEmpty ? CGRect(x: 0, y: 0, width: 160, height: 36) : bounds
            bindSliderIfNeeded()
        }

        func bindSliderIfNeeded() {
            guard let adjuster else { return }
            adjuster.volumeView = volumeView
            if let slider = PlayerAdjuster.findSlider(in: volumeView) {
                adjuster.volumeSlider = slider
                adjuster.sliderBound()
            }
        }
    }
}

/// Compact precision HUD pinned near the top edge: icon + film-signal bar + percentage.
/// Expands from its triggering edge corner with 25ms item stagger (Mode f) and GPU transform-only fill bar.
struct PlayerAdjustHUD: View {
    let side: AdjustSide
    let value: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    private var icon: String {
        switch side {
        case .brightness: value < 0.34 ? "sun.min.fill" : "sun.max.fill"
        case .volume: value <= 0.001 ? "speaker.slash.fill" : value < 0.34 ? "speaker.wave.1.fill" : value < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        }
    }

    private var originAnchor: UnitPoint {
        side == .brightness ? .topLeading : .topTrailing
    }

    var body: some View {
        let clamped = min(max(value.isFinite ? value : 0, 0), 1)
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 18)
                .modifier(ContinuityDrawerItem(index: 0, visible: appeared))
            Capsule()
                .fill(.white.opacity(0.24))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(.white)
                        .scaleEffect(x: max(0.04, clamped), y: 1, anchor: .leading)
                }
                .clipShape(Capsule())
                .frame(width: 112, height: 4)
                .animation(DS.motion(.easeOut(duration: 0.14), reduce: reduceMotion), value: clamped)
                .modifier(ContinuityDrawerItem(index: 1, visible: appeared))
            Text("\(Int((clamped * 100).rounded()))%")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 34, alignment: .trailing)
                .modifier(ContinuityDrawerItem(index: 2, visible: appeared))
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .liquidGlassCapsule(tone: .clear, onMedia: true)
        .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
        .scaleEffect((appeared || reduceMotion) ? 1 : 0.88, anchor: originAnchor)
        .opacity(appeared ? 1 : 0)
        .animation(DS.motion(DS.continuityDrawer, reduce: reduceMotion), value: appeared)
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(side == .brightness ? "亮度 \(Int(clamped * 100))%" : "音量 \(Int(clamped * 100))%")
    }
}

/// Mode f helper: staggered 25ms fade/slide entrance for items inside corner-origin drawers and player menus.
struct ContinuityDrawerItem: ViewModifier {
    let index: Int
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let delay = reduceMotion ? 0 : Double(max(0, index)) * DS.continuityStagger
        content
            .opacity(visible ? 1 : 0)
            .offset(y: (visible || reduceMotion) ? 0 : 6)
            .animation(DS.motion(DS.continuityDrawer.delay(delay), reduce: reduceMotion), value: visible)
    }
}

/// Mode f container transition: expands a control drawer from its trigger corner with Reduce Motion fallback.
struct ContinuityCornerDrawerModifier: ViewModifier {
    let anchor: UnitPoint
    let isPresented: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect((isPresented || reduceMotion) ? 1 : 0.86, anchor: anchor)
            .opacity(isPresented ? 1 : 0)
            .animation(DS.motion(DS.continuityDrawer, reduce: reduceMotion), value: isPresented)
    }
}

extension View {
    /// Applies a corner-origin continuous drawer expansion (Mode f), degrading to opacity-only under Reduce Motion.
    func continuityCornerDrawer(anchor: UnitPoint = .topTrailing, isPresented: Bool) -> some View {
        modifier(ContinuityCornerDrawerModifier(anchor: anchor, isPresented: isPresented))
    }

    /// Staggers a drawer or menu item entrance by `index * 25ms` (Mode f).
    func continuityDrawerItem(index: Int, visible: Bool) -> some View {
        modifier(ContinuityDrawerItem(index: index, visible: visible))
    }
}
