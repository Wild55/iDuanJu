import SwiftUI
import AVFoundation
import AVKit
import UIKit

struct EpisodePickerSheet: View {
    let episodes: [HGEpisode]
    let ranges: [EpisodeRange]
    let current: Int
    let onPick: (Int) -> Void
    @Environment(\.layoutMetrics) private var layout
    @State private var group = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("选集 · 共\(episodes.count)集").font(.headline).padding(.top, 18).padding(.horizontal, 20)
            if ranges.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ranges.indices, id: \.self) { i in
                            let on = i == group
                            Button { withAnimation(.compatSnappy) { group = i } } label: {
                                Text(EpisodeGroups.label(ranges[i], episodes: episodes))
                                    .font(.subheadline.weight(on ? .semibold : .regular))
                                    .padding(.horizontal, 14).padding(.vertical, 7)
                                    .background(on ? Color.white.opacity(0.18) : Color.white.opacity(0.06), in: Capsule())
                                    .foregroundStyle(.white)
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 20)
                }
            }
            let r = ranges.indices.contains(group) ? ranges[group] : EpisodeRange(0, max(0, episodes.count - 1))
            ScrollView {
                LazyVGrid(columns: layout.episodeGridItems(spacing: 8), spacing: 8) {
                    ForEach(r.start...r.end, id: \.self) { i in
                        Button { onPick(i) } label: {
                            Text("\(episodes[i].ep)").font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .background(current == i ? STVTheme.accent.opacity(0.17) : STVTheme.glass, in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(current == i ? STVTheme.accent : STVTheme.text)
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 20)
            }
        }
        .onAppear {
            if let i = ranges.firstIndex(where: { current >= $0.start && current <= $0.end }) { group = i }
        }
    }
}

struct PosterBackdrop: View {
    let url: String
    var body: some View {
        CoverView(url: url, corner: 0)
            .overlay(LinearGradient(colors: [.black.opacity(0.38), .black.opacity(0.7)],
                                    startPoint: .top, endPoint: .bottom))
        .ignoresSafeArea()
    }
}

/// Hosts the active core's video surface (AetherPlayerView or an AVPlayerLayer view); swapped when an
/// episode falls back from AetherEngine to AVPlayer.
struct PlayerLayerView: UIViewRepresentable {
    let coordinator: PlaybackCoordinator
    var fill: Bool = false
    var engine: PlayerEngineKind = .mpv

    func makeUIView(context: Context) -> PlayerRenderHost {
        let view = PlayerRenderHost()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        mount(in: view)
        return view
    }

    func updateUIView(_ view: PlayerRenderHost, context: Context) { mount(in: view) }

    static func dismantleUIView(_ view: PlayerRenderHost, coordinator: ()) {
        view.renderSurface = nil
        view.subviews.forEach { $0.removeFromSuperview() }
    }

    private func mount(in container: PlayerRenderHost) {
        coordinator.fill = fill
        let surface = coordinator.engine.surface
        surface.isHidden = false
        surface.alpha = 1
        container.renderSurface = surface
        guard surface.superview !== container else {
            if surface.frame != container.bounds { surface.frame = container.bounds }
            container.setNeedsLayout()
            return
        }
        container.subviews.forEach { $0.removeFromSuperview() }
        surface.frame = container.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(surface)
    }
}

/// Pins the engine's *actual* UIView to the viewport on every native layout, including rotation.
/// The Debug-only accessibility probe reads that render surface and its hosted video layers, not a SwiftUI wrapper.
final class PlayerRenderHost: UIView {
    weak var renderSurface: UIView?
    override init(frame: CGRect) {
        super.init(frame: frame)
        #if DEBUG
        isAccessibilityElement = true
        accessibilityIdentifier = "player.renderSurface"
        #endif
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let surface = renderSurface else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation { surface.frame = bounds; surface.layoutIfNeeded() }
        CATransaction.commit()
    }
    #if DEBUG
    override var accessibilityValue: String? {
        get {
            guard let surface = renderSurface, let window else { return "unmounted" }
            var values = ["surface": NSCoder.string(for: surface.convert(surface.bounds, to: window)),
                          "surfaceBounds": NSCoder.string(for: surface.bounds)]
            func visit(_ layer: CALayer, _ path: String) {
                if layer is AVPlayerLayer || layer is AVSampleBufferDisplayLayer {
                    values[path] = NSCoder.string(for: layer.convert(layer.bounds, to: window.layer))
                    if let av = layer as? AVPlayerLayer { values[path + ".videoRect"] = NSCoder.string(for: av.videoRect) }
                }
                for (i, child) in (layer.sublayers ?? []).enumerated() { visit(child, path + ".\(i)") }
            }
            visit(surface.layer, "renderLayer")
            let d = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys)
            return d.flatMap { String(data: $0, encoding: .utf8) }
        }
        set { }
    }
    #endif
}

// MARK: - Player touch catcher (UIKit)

/// Clear overlay that owns tap + long-press speed without blocking UIScrollView paging
/// or UINavigationController interactive pop.
///
/// Why UIKit: SwiftUI `LongPressGesture.sequenced(before: DragGesture)` — even as
/// `simultaneousGesture` — still delays/fails ScrollView pans and edge-back. A
/// `UILongPressGestureRecognizer` with `shouldRecognizeSimultaneouslyWith == true`
/// and `hitTest` returning nil on the left edge cooperates cleanly.
struct PlayerTouchCatcher: UIViewRepresentable {
    var playbackReady = true
    var edgeBackWidth: CGFloat
    var speedMode: Bool
    var locked: Bool = false
    /// Long-press speed (off for live).
    var speedEnabled = true
    var onTap: () -> Void
    /// x as a fraction of the width.
    var onDoubleTap: (CGFloat) -> Void = { _ in }
    var onSpeedBegan: () -> Void
    var onSpeedChanged: (CGSize) -> Void
    var onSpeedEnded: () -> Void
    var landscape: Bool = false
    var onAdjustBegan: (AdjustSide) -> Void = { _ in }
    var onAdjustChanged: (AdjustSide, Double) -> Void = { _, _ in }
    var onAdjustEnded: () -> Void = {}
    /// Pinch out → fill the screen, pinch in → fit (true = fill).
    var onPinchFill: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.isMultipleTouchEnabled = true   // pinch to fill / fit
        v.backgroundColor = .clear
        context.coordinator.bind(to: v)
        v.onWindowChanged = { [weak c = context.coordinator] window in c?.mountPinch(in: window) }
        return v
    }

    func updateUIView(_ uiView: CatcherView, context: Context) {
        uiView.edgeBackWidth = edgeBackWidth
        let c = context.coordinator
        c.onTap = onTap
        c.onDoubleTap = onDoubleTap
        c.onSpeedBegan = onSpeedBegan
        c.onSpeedChanged = onSpeedChanged
        c.onSpeedEnded = onSpeedEnded
        c.landscape = landscape
        c.speedMode = speedMode
        c.onAdjustBegan = onAdjustBegan
        c.onAdjustChanged = onAdjustChanged
        c.onAdjustEnded = onAdjustEnded
        c.onPinchFill = onPinchFill
        c.pinch.isEnabled = playbackReady && !locked && !speedMode
        // While speed HUD is up, keep catcher receiving the finger; chrome is hit-disabled.
        uiView.isUserInteractionEnabled = true
        c.longPress.isEnabled = playbackReady && !locked && speedEnabled
        c.adjustPan.isEnabled = !locked
        c.doubleTapEnabled = playbackReady && !speedMode && !locked
        c.tap.isEnabled = !speedMode
    }

    static func dismantleUIView(_ uiView: CatcherView, coordinator: Coordinator) {
        uiView.onWindowChanged = nil
        coordinator.mountPinch(in: nil)
        // A page can be recycled while it still owns the press (auto-advance / swipe), which would
        // otherwise leave the speed HUD stuck without an .ended callback.
        coordinator.cancelSpeedIfNeeded()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: () -> Void = {}
        var onDoubleTap: (CGFloat) -> Void = { _ in }
        var onSpeedBegan: () -> Void = {}
        var onSpeedChanged: (CGSize) -> Void = { _ in }
        var onSpeedEnded: () -> Void = {}
        var landscape = false
        var speedMode = false
        var onAdjustBegan: (AdjustSide) -> Void = { _ in }
        var onAdjustChanged: (AdjustSide, Double) -> Void = { _, _ in }
        var onAdjustEnded: () -> Void = {}
        var onPinchFill: (Bool) -> Void = { _ in }
        let pinch = UIPinchGestureRecognizer()
        let tap = UITapGestureRecognizer()
        /// Double taps are recognised from single-tap timing (no UITapGestureRecognizer(2)), so a single tap
        /// acts at once instead of waiting ~0.3 s for a second tap that may never come.
        var doubleTapEnabled = true
        private var lastTap: (at: Date, x: CGFloat)?
        /// After a side double tap, further taps on that side keep seeking until this time.
        private var streak: (until: Date, right: Bool)?
        let longPress = UILongPressGestureRecognizer()
        /// Brightness / volume vertical pan (outer fifths, leaving the middle for paging).
        let adjustPan = UIPanGestureRecognizer()
        private var adjustSide: AdjustSide?
        private var speedOrigin: CGPoint = .zero
        private var speedArmed = false
        private weak var view: CatcherView?

        func bind(to view: CatcherView) {
            self.view = view
            tap.addTarget(self, action: #selector(handleTap))
            tap.delegate = self
            tap.cancelsTouchesInView = false
            longPress.addTarget(self, action: #selector(handleLongPress))
            longPress.delegate = self
            longPress.minimumPressDuration = 0.45
            // Small movement tolerance so a vertical page flick cancels speed long-press quickly.
            longPress.allowableMovement = 10
            longPress.cancelsTouchesInView = false
            adjustPan.addTarget(self, action: #selector(handleAdjust))
            adjustPan.delegate = self
            adjustPan.maximumNumberOfTouches = 1
            adjustPan.cancelsTouchesInView = false
            view.addGestureRecognizer(tap)
            view.addGestureRecognizer(longPress)
            view.addGestureRecognizer(adjustPan)
            pinch.addTarget(self, action: #selector(handlePinch))
            pinch.delegate = self
            pinch.cancelsTouchesInView = false
            // Mounted on the containing window once available; see `mountPinch`.
            // Prefer long-press over tap when both could fire (hold, don't tap).
            tap.require(toFail: longPress)
        }

        private weak var pinchWindow: UIWindow?
        func mountPinch(in window: UIWindow?) {
            guard pinchWindow !== window else { return }
            pinchWindow?.removeGestureRecognizer(pinch)
            pinchWindow = window
            window?.addGestureRecognizer(pinch)
        }

        @objc private func handleTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended, let view else { return }
            tapped(at: g.location(in: view), in: view)
        }

        /// Single tap now; second tap near the first = double tap; side streak keeps seeking.
        /// Window 0.45 s (1.0.55, was 0.3): timing runs recognition-to-
        /// recognition and tap.require(toFail: longPress) defers each
        /// recognition to finger-up, so a natural double tap with a
        /// slightly long press per tap exceeded 0.3 s and degraded into
        /// two singles that only flashed the chrome — paused users had
        /// to double-tap several times to resume.
        private func tapped(at p: CGPoint, in view: UIView) {
            let x = p.x / max(1, view.bounds.width), now = Date()
            let side: Bool? = x < 1.0 / 3 ? false : (x > 2.0 / 3 ? true : nil)
            guard doubleTapEnabled else { onTap(); return }
            if let s = streak, now < s.until, side == s.right {
                streak = (now.addingTimeInterval(0.7), s.right)
                onDoubleTap(x); return
            }
            streak = nil
            if let l = lastTap, now.timeIntervalSince(l.at) < 0.45, abs(l.x - x) < 0.2 {
                lastTap = nil
                if let side { streak = (now.addingTimeInterval(0.7), side) }
                onDoubleTap(x); return
            }
            lastTap = (now, x)
            onTap()
        }

        @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
            guard let view else { return }
            let loc = g.location(in: view)
            switch g.state {
            case .began:
                speedArmed = true
                speedOrigin = loc
                onSpeedBegan()
            case .changed:
                guard speedArmed else { return }
                let t = CGSize(width: loc.x - speedOrigin.x, height: loc.y - speedOrigin.y)
                onSpeedChanged(t)
            case .ended, .cancelled, .failed:
                // Only end if we actually entered speed mode — a cancelled/failed press
                // (vertical flick) must not call restoreLockedOrNormal().
                if speedArmed {
                    speedArmed = false
                    onSpeedEnded()
                }
            default:
                break
            }
        }

        private var pinchDecided = false

        func cancelSpeedIfNeeded() {
            guard speedArmed else { return }
            speedArmed = false
            onSpeedEnded()
        }
        @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
            if g.state == .began { pinchDecided = false }
            // Decide once, but never disable/re-enable the recognizer mid-stream: that can lose the
            // following inward gesture while UIKit is still ending the cancelled previous gesture.
            guard g.state == .changed, !pinchDecided, abs(g.scale - 1) > 0.12 else { return }
            pinchDecided = true
            onPinchFill(g.scale > 1)
        }

        @objc private func handleAdjust(_ g: UIPanGestureRecognizer) {
            guard let view else { return }
            switch g.state {
            case .began:
                adjustSide = Coordinator.side(g, in: view, landscape: landscape)
                if let s = adjustSide { onAdjustBegan(s) }
            case .changed:
                guard let s = adjustSide else { return }
                let usable = max(200, view.bounds.height * 0.75)
                onAdjustChanged(s, Double(-g.translation(in: view).y / usable))
            case .ended, .cancelled, .failed:
                if adjustSide != nil { onAdjustEnded() }
                adjustSide = nil
            default: break
            }
        }

        static func side(_ g: UIGestureRecognizer, in view: CatcherView, landscape: Bool) -> AdjustSide? {
            PlayerAdjuster.zone(x: g.location(in: view).x, width: view.bounds.width, landscape: landscape, edge: view.edgeBackWidth)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // The adjust pan owns its touch exclusively (no paging/speed at the same time);
            // tap + long-press always coexist with UIScrollView pan + interactive pop.
            if gestureRecognizer === adjustPan || otherGestureRecognizer === adjustPan { return false }
            return true
        }

        /// In the edge strips the feed's paging pan waits for the adjust pan to fail; in the middle the
        /// adjust pan fails on its first move (gestureRecognizerShouldBegin) so paging is not delayed.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === adjustPan, otherGestureRecognizer !== adjustPan else { return false }
            return otherGestureRecognizer is UIPanGestureRecognizer
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let view else { return true }
            let x = gestureRecognizer.location(in: view).x
            // Left strip reserved for interactive pop — never claim it.
            if gestureRecognizer !== pinch, x < view.edgeBackWidth { return false }
            if gestureRecognizer === adjustPan, let pan = gestureRecognizer as? UIPanGestureRecognizer {
                guard !speedMode, Coordinator.side(pan, in: view, landscape: landscape) != nil else { return false }
                let v = pan.velocity(in: view)
                return abs(v.y) > abs(v.x) * 1.2
            }
            return true
        }
    }

    final class CatcherView: UIView {
        var onWindowChanged: ((UIWindow?) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); onWindowChanged?(window) }
        var edgeBackWidth: CGFloat = 36

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            // Pass left-edge touches through so nav interactivePop can begin.
            if point.x < edgeBackWidth { return nil }
            guard self.point(inside: point, with: event) else { return nil }
            return self
        }
    }
}

/// iOS 18+ paging episode feed using explicit `ScrollPosition` + exact y-offset synchronization.
/// Avoids SwiftUI's `LazyVStack` initial `.scrollPosition(id:)` stall at page 0 when opening episode N > 0.
@available(iOS 18.0, *)
struct EpisodeFeed18<Stage: View>: View {
    let count: Int
    let current: Int?
    let pageSize: CGSize
    let feed: FeedOffset
    let isScrollDisabled: Bool
    @Binding var feedSettled: Bool
    let onSelect: (Int) -> Void
    let onSettledCheck: () -> Void
    @ViewBuilder let stage: (Int) -> Stage

    private final class ScrollStateBox {
        var lastOffsetY: CGFloat = 0
        var userScrollActive = false
        var isDeceleratingOrInteracting = false
        var programmaticScrollUntil: Date = .distantPast
        var syncedPageHeight: CGFloat = 0
    }

    @State private var position: ScrollPosition
    @State private var alignedOnce = false
    @State private var box = ScrollStateBox()

    init(
        count: Int,
        current: Int?,
        pageSize: CGSize,
        feed: FeedOffset,
        isScrollDisabled: Bool,
        feedSettled: Binding<Bool>,
        onSelect: @escaping (Int) -> Void,
        onSettledCheck: @escaping () -> Void,
        @ViewBuilder stage: @escaping (Int) -> Stage
    ) {
        self.count = count
        self.current = current
        self.pageSize = pageSize
        self.feed = feed
        self.isScrollDisabled = isScrollDisabled
        self._feedSettled = feedSettled
        self.onSelect = onSelect
        self.onSettledCheck = onSettledCheck
        self.stage = stage
        self._position = State(initialValue: ScrollPosition(id: current, anchor: .top))
    }

    private var syncKey: String {
        "\(current ?? -1)|\(count)|\(Int(pageSize.height.rounded()))"
    }

    var body: some View {
        let pageW = max(1, pageSize.width)
        let pageH = max(1, pageSize.height)
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { i in
                    stage(i)
                        .frame(width: pageW, height: pageH)
                        .id(i)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollIndicators(.hidden)
        .scrollPosition($position, anchor: .top)
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, y in
            box.lastOffsetY = y
            if alignedOnce || !feedSettled {
                feed.y = y
            }
        }
        .onScrollPhaseChange { oldPhase, phase in
            let activelyDragging = phase == .interacting || phase == .decelerating
            box.isDeceleratingOrInteracting = activelyDragging
            if oldPhase == .interacting || phase == .interacting || oldPhase == .decelerating || phase == .decelerating {
                box.userScrollActive = true
            }
            // Only mark unsettled during genuine user drag/deceleration so a cancelled programmatic `scrollTo`
            // animation can never strand `feedSettled = false` and push `videoLayer` off-screen into black.
            let settled = !activelyDragging
            if feedSettled != settled { feedSettled = settled }
            if phase == .idle {
                if let landed = EpisodeFeedSyncMath.shouldSelectOnSettle(
                    alignedOnce: alignedOnce,
                    userInitiatedScroll: box.userScrollActive,
                    now: Date(),
                    programmaticScrollUntil: box.programmaticScrollUntil,
                    pageHeight: pageH,
                    syncedPageHeight: box.syncedPageHeight,
                    count: count,
                    lastOffsetY: box.lastOffsetY,
                    current: current
                ) {
                    onSelect(landed)
                }
                box.userScrollActive = false
                onSettledCheck()
            }
        }
        .onChange(of: isScrollDisabled) { _, disabled in
            if disabled {
                box.userScrollActive = false
                box.isDeceleratingOrInteracting = false
                if !feedSettled { feedSettled = true }
            }
        }
        .onChange(of: position.viewID(type: Int.self)) { _, newID in
            guard alignedOnce, box.userScrollActive, abs(pageH - box.syncedPageHeight) <= 1,
                  Date() >= box.programmaticScrollUntil, !feedSettled, let newID, newID != current else { return }
            onSelect(newID)
        }
        .task(id: syncKey) {
            guard let target = current, count > 0, pageSize.height > 1 else { return }
            let heightChanged = abs(pageH - box.syncedPageHeight) > 1
            if alignedOnce && !heightChanged && box.isDeceleratingOrInteracting {
                // Do not fight active user deceleration with premature `position.scrollTo`;
                // native paging settles smoothly and `onScrollPhaseChange(.idle)` reconciles if needed.
                return
            }
            box.userScrollActive = false
            box.syncedPageHeight = pageH
            let expectedY = CGFloat(target) * pageH
            feed.y = expectedY
            if abs(box.lastOffsetY - expectedY) > 2 || position.viewID(type: Int.self) != target {
                box.programmaticScrollUntil = Date().addingTimeInterval(0.45)
                position.scrollTo(y: expectedY)
                for delayMs in [16, 60, 140] {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, !box.isDeceleratingOrInteracting else { return }
                    if abs(box.lastOffsetY - expectedY) > 2 {
                        box.programmaticScrollUntil = Date().addingTimeInterval(0.35)
                        position.scrollTo(y: expectedY)
                    } else {
                        break
                    }
                }
            }
            if !Task.isCancelled && !box.isDeceleratingOrInteracting {
                feed.y = expectedY
                box.syncedPageHeight = pageH
                if !alignedOnce { alignedOnce = true }
                if !feedSettled { feedSettled = true }
            }
        }
        .accessibilityIdentifier("player.feed")
        .accessibilityValue(feedSettled ? "idle" : "scrolling")
        .scrollDisabled(isScrollDisabled)
    }
}

/// Pure settle-selection guard for `EpisodeFeed18`, exposed for unit testing.
enum EpisodeFeedSyncMath {
    static func shouldSelectOnSettle(
        alignedOnce: Bool,
        userInitiatedScroll: Bool,
        now: Date,
        programmaticScrollUntil: Date,
        pageHeight: CGFloat,
        syncedPageHeight: CGFloat,
        count: Int,
        lastOffsetY: CGFloat,
        current: Int?
    ) -> Int? {
        guard alignedOnce, userInitiatedScroll, now >= programmaticScrollUntil,
              pageHeight > 1, abs(pageHeight - syncedPageHeight) <= 1, count > 0 else { return nil }
        let landed = max(0, min(count - 1, Int((lastOffsetY / pageHeight).rounded())))
        return landed != current ? landed : nil
    }
}

/// Pure offset math for `FeedDrift`, exposed for unit testing.
enum FeedDriftMath {
    static func offset(feedY: CGFloat, index: Int, page: CGFloat, active: Bool) -> CGFloat {
        guard active, page > 0 else { return 0 }
        return -max(-page, min(page, feedY - CGFloat(index) * page))
    }
}

/// Feed scroll position, shared by reference (see `PlayerScreen.feed`).
@MainActor final class FeedOffset: ObservableObject {
    @Published var y: CGFloat = 0
}

/// Moves its content with the feed while actively scrolling; snaps to 0 when settled so a stale scroll offset
/// can never strand the video layer off-screen.
struct FeedDrift<Content: View>: View {
    @ObservedObject var feed: FeedOffset
    let index: Int
    let page: CGFloat
    let active: Bool
    @ViewBuilder let content: Content
    var body: some View {
        content.offset(y: FeedDriftMath.offset(feedY: feed.y, index: index, page: page, active: active))
    }
}

/// Auto-hiding player chrome: fades out, stops taking touches and (unless asked) leaves the
/// accessibility tree, while keeping its layout so the always-on title / progress bar never jump.
struct ChromeFade: ViewModifier {
    let on: Bool
    var keepAccessible = false
    func body(content: Content) -> some View {
        content.opacity(on ? 1 : 0).allowsHitTesting(on).accessibilityHidden(!on && !keepAccessible)
    }
}
