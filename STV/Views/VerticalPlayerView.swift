import SwiftUI
import Combine
import Network
import CoreTelephony
import AVFoundation
import AVKit
import UIKit


/// Idle-timer policy for video playback so active long-video watching prevents screen auto-lock.
enum PlaybackIdleTimerPolicy {
    static func shouldKeepScreenAwake(
        paused: Bool,
        pipActive: Bool,
        backgrounded: Bool,
        sceneActive: Bool,
        isAudioOnly: Bool
    ) -> Bool {
        !paused && !pipActive && !backgrounded && sceneActive && !isAudioOnly
    }
}

/// Governs passive episode-switch OSD toasts so switches never flash the progress bar or center episode pill.
enum EpisodeSwitchOverlayPolicy {
    static func shouldShowEpisodeToast(
        isIOS18OrNewer: Bool,
        isLive: Bool,
        isChannelList: Bool,
        isAutoAdvance: Bool,
        hideEpisodeToast: Bool
    ) -> Bool {
        if hideEpisodeToast { return false }
        if isChannelList { return true }
        if isLive || isAutoAdvance { return false }
        return !isIOS18OrNewer
    }

    static let revealChromeOnEpisodeToast = false
}

/// Route entry. Hosts one `PlayerScreen` per series so switching season (多季) rebuilds the coordinator cleanly.
struct VerticalPlayerView: View {
    let series: HGSeries
    let startIndex: Int?
    var existingCoordinator: PlaybackCoordinator? = nil
    @State private var switched: HGSeries?

    var body: some View {
        let s = switched ?? series
        PlayerScreen(series: s, startIndex: switched == nil ? startIndex : nil,
                     existingCoordinator: switched == nil ? existingCoordinator : nil) { next in switched = next }
            .id(s.id)
    }
}

struct PlayerScreen: View {
    let series: HGSeries
    let startIndex: Int?
    private let suppliedDetail: HGSeriesDetail?
    var onSwitchSeries: (HGSeries) -> Void = { _ in }
    @StateObject private var co: PlaybackCoordinator
    @State private var seasons: [HGSeries] = []
    @ObservedObject private var danmaku = DanmakuSettings.shared
    /// 画面铺满 (aspectFill) vs 完整自适应 (aspect) — hongguo-open-player fitMode.
    @AppStorage("stv.player.fill") private var fillScreen = false
    /// Technical info strip (⋯ → 技术信息).
    @AppStorage("stv.player.tech") private var showTech = true
    /// Hide the centre 「第 X 集」 episode toast shown on switches/auto-advance.
    @AppStorage("stv.player.hideEpisodeToast") private var hideEpisodeToast = false
    @State private var muted = false
    @State private var osd: String?
    @State private var verifyTarget: VerifyTarget?
    @StateObject private var adjuster = PlayerAdjuster()
    @State private var loadError: Error?
    @State private var showChrome = true
    @State private var lastInteraction = Date()
    /// PR10 7cda81c: suppress centre transport until an explicit reveal after an episode change.
    @State private var centerSuppressed = false
    @State private var scrubbing = false
    @State private var locked = false
    @State private var altSources: [HGSeries] = []
    /// nil = not searched yet, false = searching, true = done.
    @State private var altSearched: Bool?
    @State private var noAutoHide = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var panel: PlayerPanel?
    @State private var stableSafeTop: CGFloat = 0
    @State private var speedMode = false
    @State private var previewRate: Double = 1.0
    @State private var pendingLock = false
    @State private var pendingCancel = false
    @State private var statusBarOwner = UUID()
    @State private var speedBaseIndex = 0
    @State private var lastStepOffset = 0
    @State private var padDrawerOpen = true
    @State private var airPlayActive = false
    @StateObject private var dlna = DLNACaster()
    @State private var showDLNA = false
    @State private var castSheetWasPlaying = false
    @State private var castScrub: Double?
    @State private var nextDramaPick: NextDramaPick?
    @State private var favoriteTick = 0
    /// Feed content offset: the shared video layer rides along with the page. Held as a plain reference so a scrolling
    /// feed moves the video layer only and never re-evaluates this page.
    @State private var feed = FeedOffset()
    /// Running double-tap seek (+10/+20/… s) and which side it is on; drives the side bubble.
    @State private var seekRun: (total: Int, at: Date)?
    @Environment(\.verticalSizeClass) private var vClass
    @Environment(\.layoutMetrics) private var layoutMetrics
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LibraryStore.shared

    private var keepScreenAwake: Bool {
        PlaybackIdleTimerPolicy.shouldKeepScreenAwake(
            paused: co.paused,
            pipActive: co.pipActive,
            backgrounded: co.backgrounded,
            sceneActive: scenePhase == .active,
            isAudioOnly: co.openedContainer == .audio
        )
    }

    private var landscape: Bool { vClass == .compact || (layoutMetrics.isTabletCanvas && layoutMetrics.isLandscape) }
    private var canShowPadSplit: Bool {
        layoutMetrics.isTabletCanvas && layoutMetrics.isLandscape && layoutMetrics.width >= 840 && aspect < 1.0 && !co.pipActive && !co.episodes.isEmpty
    }

    init(series: HGSeries, startIndex: Int?, detail: HGSeriesDetail? = nil, resolve: ((Int) async throws -> PlaybackCoordinator.Source)? = nil, existingCoordinator: PlaybackCoordinator? = nil, onSwitchSeries: @escaping (HGSeries) -> Void = { _ in }) {
        self.series = series; self.startIndex = startIndex; self.onSwitchSeries = onSwitchSeries
        suppliedDetail = detail
        _co = StateObject(wrappedValue: existingCoordinator ?? PlaybackCoordinator(series: series, resolve: resolve))
    }

    // MARK: Geometry

    /// Video aspect (w/h): the item's presentation size once known, else a guess from the series.
    private var aspect: CGFloat {
        if co.videoSize.width > 0, co.videoSize.height > 0 { return co.videoSize.width / co.videoSize.height }
        return series.orientation == "portrait" || (!series.source.isLongVideo && series.orientation != "landscape") ? 9.0 / 16 : 16.0 / 9
    }
    private var isPortraitVideo: Bool { aspect < 1.0 }

    /// Immutable render viewport. Expanded/compact controls are independent overlays, never an inset.
    private func videoArea(_ full: CGSize) -> CGRect {
        return CGRect(origin: .zero, size: full)
    }

    private func videoRect(_ area: CGRect) -> CGRect {
        if fillScreen { return area }
        let a = aspect
        var w = area.width, h = w / a
        if h > area.height { h = area.height; w = h * a }
        return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
    }

    var body: some View {
        HStack(spacing: 0) {
        GeometryReader { outer in
            let ins = outer.safeAreaInsets
            GeometryReader { geo in
                let full = geo.size
                let area = videoArea(full)
                let rect = videoRect(area)
                ZStack(alignment: .topLeading) {
                    Color.black
                    // A single in-window layer remains the PiP source across paging, rotation and buffering.
                    FeedDrift(feed: feed, index: co.current ?? 0, page: full.height, active: !feedSettled) {
                        videoLayer.frame(width: area.width, height: area.height)
                    }
                    .offset(x: area.minX, y: area.minY)
                    .allowsHitTesting(false)
                    if let held = co.heldFrame, held.index != co.current {
                        // Previous episode's last frame, riding with the swipe until the next one is on screen.
                        // Same-episode held frames must NOT use this unconditional
                        // layer (1.0.52c): it latched over the live picture after
                        // background returns — clock/subtitles moved, picture
                        // stayed frozen, seeks never refreshed it. Same-episode
                        // buffering uses the conditional layer below.
                        FeedDrift(feed: feed, index: held.index, page: full.height, active: !feedSettled) {
                            // True frozen frame (decoded picture, 1.0.45):
                            // keep its aspect, black bars like the video.
                            ZStack {
                                Color.black
                                Image(uiImage: held.image).resizable()
                                    .aspectRatio(contentMode: fillScreen ? .fill : .fit)
                            }
                            .frame(width: area.width, height: area.height)
                            .clipped()
                        }
                        .offset(x: area.minX, y: area.minY)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    Group {
                        if co.current != nil {
                            episodeFeed(full)
                        } else if let loadError {
                            ErrorStateView(error: loadError) { Task { await load() } }
                        } else {
                            Color.black
                                .overlay(PlayerLoading())
                        }
                    }
                    .frame(width: full.width, height: full.height)
                    // Buffering frozen frame ABOVE the feed (1.0.51): the held
                    // overlay under episodeFeed was covered by the stage's
                    // black surface during normal rebuffering, so buffering
                    // showed black instead of the current frame. Show it
                    // whenever buffering/recovering/seeking, both kernels;
                    // never the poster.
                    // Stall self-pause included (1.0.52b): transportPaused
                    // with play intent is a buffering stall, not a user
                    // pause — the frozen frame must stay up, never black.
                    if let held = co.heldFrame, held.index == co.current, co.seekPictureTarget == nil,
                       co.waitingForMedia || co.recoveringIndex == held.index || !co.hasFirstFrame
                        || (co.transportPaused && co.wantsPlayback) {
                        ZStack {
                            Color.black
                            Image(uiImage: held.image).resizable()
                                .aspectRatio(contentMode: fillScreen ? .fill : .fit)
                        }
                        .frame(width: area.width, height: area.height)
                        .clipped()
                        .offset(x: area.minX, y: area.minY)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    let inPiP = co.pipActive && !co.restoringPiP
                    if !inPiP {
                        PlayerSubtitleOverlay(telemetry: co.telemetry, landscape: landscape, bottom: (landscape ? 70 : 200) + ins.bottom)
                            .frame(width: full.width, height: full.height)
                    }
                    let previewDanmaku = panel == .danmaku
                    if danmakuAvailable, !inPiP,
                       (previewDanmaku || (danmaku.enabled && co.current != nil)) {
                        danmakuLayer(co.current ?? 0, full: full, ins: ins, previewActive: previewDanmaku)
                    }
                    // Expanded controls alone need contrast scrims. Compact always-on chrome is transparent.
                    if !inPiP, dlna.casting == nil, controlsVisible && !locked && !previewDanmaku {
                        gradients(full)
                    }
                    if dlna.casting != nil {
                        castingControlPage(full, ins: ins)
                    }
                    if panel != nil {
                        Color.black.opacity(previewDanmaku ? 0.001 : 0.32).frame(width: full.width, height: full.height)
                            .contentShape(Rectangle()).onTapGesture { closePanel() }
                            .accessibilityIdentifier("player.scrim")
                    }
                    if co.finaleEnded, let pick = nextDramaPick, !inPiP {
                        NextDramaOverlayCard(
                            pick: pick,
                            paused: panel != nil,
                            onPlayNow: {
                                co.clearFinale()
                                onSwitchSeries(pick.series)
                            },
                            onShuffle: {
                                Task {
                                    await NextDramaRecommender.shared.skip(pick.series.seriesId)
                                    let watched = Set(library.continueWatching.map(\.series.seriesId))
                                    if let d = co.detail {
                                        nextDramaPick = await NextDramaRecommender.shared.pickNextDrama(current: d, seasons: seasons, watched: watched)
                                    }
                                    if nextDramaPick == nil { co.clearFinale() }
                                }
                            },
                            onCancel: { co.clearFinale() }
                        )
                        .position(x: full.width / 2, y: full.height / 2)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                    if inPiP {
                        Button { co.togglePiP() } label: { PlayerGlassPill(title: "返回播放器", symbol: "pip.exit", height: 46) }
                        .buttonStyle(PressScale())
                        .position(x: full.width / 2, y: full.height / 2)
                        // Gesture-only return while PiP is up (user
                        // 2026-12-25): a reliable left-edge swipe that
                        // the feed cannot swallow.
                        Color.clear.frame(width: 36, height: full.height)
                            .contentShape(Rectangle())
                            .position(x: 18, y: full.height / 2)
                            .gesture(DragGesture(minimumDistance: 24).onEnded { v in
                                if v.translation.width > 60, abs(v.translation.height) < 80 { exitPlayer() }
                            })
                    } else {
                        if locked {
                            if controlsVisible { lockOnly(full, ins: ins).transition(.opacity) }
                        } else if co.isLive, controlsVisible, !centerSuppressed, co.current != nil, co.readyIndex == co.current, !scrubbing, panel == nil {
                            PlayerCenterControls(co: co, onInteract: flashChrome, spacing: landscape ? 72 : 44)
                                .position(x: landscape ? full.width / 2 : rect.midX, y: landscape ? full.height / 2 : rect.midY)
                                .transition(.opacity)
                        }
                        // Full controls appear only when HUD chrome is shown; immersive playback stays clean.
                        if !previewDanmaku, dlna.casting == nil {
                            controls(full, ins: ins, chrome: controlsVisible && !locked, interactive: !locked && !speedMode)
                        }
                    }
                    if let p = panel, !locked, !inPiP {
                        popover(p, full: full, ins: ins)
                    }
                    if let run = seekRun {
                        Label("\(run.total > 0 ? "+" : "−")\(abs(run.total)) 秒", systemImage: run.total > 0 ? "forward.fill" : "backward.fill")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .liquidGlassCapsule(tone: .clear, onMedia: true)
                            .position(x: run.total > 0 ? full.width * 0.75 : full.width * 0.25, y: landscape ? full.height / 2 - 70 : rect.midY - 70)
                            .transition(.opacity).allowsHitTesting(false)
                            .accessibilityIdentifier("player.seekRun")
                    }
                    if let osd {
                        Text(osd).font(.subheadline.weight(.semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .liquidGlass(corner: 20, tone: .panel, onMedia: true)
                            .padding(.horizontal, 24)
                            .position(x: full.width / 2, y: landscape ? full.height / 2 : rect.midY - 70)
                            .transition(.opacity).allowsHitTesting(false).accessibilityIdentifier("player.osd")
                    }
                    if let h = adjuster.hud, !speedMode {
                        // 1.0.93: below the top button row — centred at
                        // top it overlapped favourite/more (user photo).
                        PlayerAdjustHUD(side: h.side, value: h.value)
                            .position(x: full.width / 2, y: (landscape ? 24 : ins.top + 10) + 72)
                            .transition(.opacity).allowsHitTesting(false)
                    }
                    if adjuster.volumeBridgeMounted {
                        HiddenVolumeView(adjuster: adjuster)
                            .frame(width: 160, height: 36)
                            .offset(x: -3000, y: -3000)
                            .allowsHitTesting(false)
                    }
                    if speedMode {
                        PlayerSpeedHUD(rate: previewRate, pendingLock: pendingLock, pendingCancel: pendingCancel,
                                       hasLockedRate: co.lockedRate != nil)
                            .position(x: full.width / 2, y: (landscape ? 20 : ins.top + 10) + 18)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                            .allowsHitTesting(false)
                    }
                    if canShowPadSplit && !padDrawerOpen && controlsVisible {
                        Button { withAnimation(.compatSnappy) { padDrawerOpen = true } } label: {
                            PlayerGlassPill(title: "展开选集", symbol: "sidebar.trailing")
                        }
                        .buttonStyle(PressScale())
                        .position(x: full.width - 58 - ins.trailing, y: ins.top + 32)
                    }
                }
                .frame(width: full.width, height: full.height)
            }
            // GeometryReader can receive an unspecified width from the iPad drawer HStack.
            // Keep the player viewport at the available width when the drawer is absent.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
        }
        if canShowPadSplit && padDrawerOpen {
            padSplitDrawer
                .frame(width: 340)
                .transition(.move(edge: .trailing).combined(with: .opacity))
        }
        }
        .background(Color.black.ignoresSafeArea())
        .background(InteractivePopEnabler())
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .persistentSystemOverlays(.hidden)
        .task(id: co.current) {
            guard !series.source.isLongVideo, !series.source.isLivePlugin, !co.channelList, suppliedDetail == nil, co.autoNextDrama,
                  let cur = co.current, let d = co.detail, !co.episodes.isEmpty,
                  cur >= co.episodes.count - 2, nextDramaPick == nil else { return }
            let watched = Set(library.continueWatching.map(\.series.seriesId))
            nextDramaPick = await NextDramaRecommender.shared.pickNextDrama(current: d, seasons: seasons, watched: watched)
        }
        .task {
            // Portrait videos lock auto-rotation to portrait on phones so tilting the phone never
            // flips vertical short dramas sideways; landscape videos unlock sensor rotation.
            if isPortraitVideo { OrientationGate.lockPortrait() } else { OrientationGate.unlock() }
            co.start()
            if co.current == nil { await load() }
        }
        .compatOnChange(of: isPortraitVideo) { portrait in
            if portrait {
                if !landscape { OrientationGate.lockPortrait() }
            } else {
                OrientationGate.unlock()
            }
        }
        .task { await screenshotHooks() }
        .task(id: lastInteraction) {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !noAutoHide, !co.paused || locked else { return }
            withAnimation(.easeOut(duration: 0.2)) { showChrome = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            co.didEnterBackground()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            co.willEnterForeground()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            co.didBecomeActive()
            flashChrome()
            StatusBarGate.shared.update(
                owner: statusBarOwner,
                hidden: landscape || !controlsVisible || panel == .danmaku,
                style: .lightContent,
                homeIndicatorAutoHidden: true,
                animated: false
            )
        }
        .dsDialog("画中画暂不可用", isPresented: Binding(get: { co.pipError != nil }, set: { if !$0 { co.pipError = nil } }), message: co.pipError) {
            [.primary("好") { co.pipError = nil }]
        }
        .onAppear {
            co.reclaimFromPiPRetention()
            MusicPlayerEngine.shared.enterImmersive("video")
            StatusBarGate.shared.acquire(
                owner: statusBarOwner,
                hidden: landscape || !controlsVisible || panel == .danmaku,
                style: .lightContent,
                homeIndicatorAutoHidden: true,
                animated: false
            )
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        }
        .compatOnChange(of: keepScreenAwake) { awake in
            UIApplication.shared.isIdleTimerDisabled = awake
        }
        .compatOnChange(of: landscape || !controlsVisible || panel == .danmaku) { hideBar in
            // Not animated: this fires on every rotation, and a second
            // status-bar animation competing with the rotation transition
            // dropped frames (1.0.51 fix).
            StatusBarGate.shared.update(
                owner: statusBarOwner,
                hidden: hideBar,
                style: .lightContent,
                homeIndicatorAutoHidden: true,
                animated: false
            )
        }
        .sheet(isPresented: $showDLNA, onDismiss: {
            if dlna.casting == nil, castSheetWasPlaying { co.setPaused(false) }
            castSheetWasPlaying = false
        }) {
            NavigationView {
                List {
                    if dlna.searching { HStack { ProgressView(); Text("正在搜索设备…") } }
                    ForEach(dlna.devices) { dev in
                        Button(dev.name) {
                            if let url = co.castURL {
                                let sub = url.absoluteString.contains("master.m3u8")
                                    ? URL(string: url.absoluteString.replacingOccurrences(of: "master.m3u8", with: "sub.srt?n=0")) : nil
                                let plain = URL(string: url.absoluteString.replacingOccurrences(of: "master.m3u8", with: "p.m3u8")) ?? url
                                Task { await dlna.cast(to: dev, url: plain, title: series.title, startAt: co.time, subtitleURL: sub, duration: co.duration); co.setPaused(true) }
                            }
                            showDLNA = false
                        }
                    }
                    if dlna.casting != nil {
                        Button("停止投屏", role: .destructive) { Task { await dlna.stop() }; showDLNA = false }
                    }
                }
                .navigationTitle("选择投屏设备")
                .presentationDetents([.medium, .large])
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { dlna.search() } label: {
                            if dlna.searching { ProgressView() }
                            else { Label("刷新", systemImage: "arrow.clockwise") }
                        }
                        .disabled(dlna.searching)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            airPlayActive = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            MusicPlayerEngine.shared.leaveImmersive("video")
            StatusBarGate.shared.release(owner: statusBarOwner, animated: false)
            adjuster.restoreBrightness()
            OrientationGate.lockPortrait()
            // Deferred (see exitPlayer): synchronous teardown here ran
            // inside the pop/rotation transition and stuttered it.
            co.scheduleTeardown("onDisappear")
        }
        .compatOnChange(of: dlna.casting) { dev in
            installCastRemote(active: dev != nil)
        }
        .compatOnChange(of: dlna.tvStopCount) { _ in
            // TV stopped from its own remote (1.0.91): resume locally
            // at the cast position instead of leaving a paused page.
            let pos = dlna.position
            if co.duration > 0, pos > 0 { co.seek(fraction: min(0.999, pos / co.duration)) }
            co.setPaused(false)
        }
        .compatOnChange(of: co.notice) { text in
            guard let text else { return }
            showOSD(text)
            co.notice = nil
        }
        .compatOnChange(of: co.isLive) { live in
            guard live else { return }
            if panel == .rates { panel = nil }
            speedMode = false
        }
        .compatOnChange(of: co.current) { new in
            scrubbing = false
            // Auto-advance tears down the page that owns the active long-press recognizer, so its
            // .ended never fires. Without this reset the "倍速播放中" HUD stays on screen while the
            // next episode actually plays at normal speed (#104).
            if speedMode {
                speedMode = false
                pendingLock = false
                pendingCancel = false
                co.restoreLockedOrNormal()
            }
            if let new, co.channelList, co.episodes.indices.contains(new) {
                LiveHooks.remember(co.episodes[new], in: series)
                if EpisodeSwitchOverlayPolicy.shouldShowEpisodeToast(
                    isIOS18OrNewer: true,
                    isLive: co.isLive,
                    isChannelList: true,
                    isAutoAdvance: co.lastAdvanceWasAuto,
                    hideEpisodeToast: hideEpisodeToast
                ) {
                    showOSD("\(new + 1)  \(co.episodes[new].title)", revealChrome: EpisodeSwitchOverlayPolicy.revealChromeOnEpisodeToast)
                }
                return
            }
            if let new {
                centerSuppressed = true
                if co.lastTransitionKind == .seamlessAuto && co.readyIndex == new && co.hasFirstFrame {
                    revealedIndex = new
                    releaseHeldIfSettled()
                }
                if co.lastAdvanceWasAuto {
                    if showChrome {
                        withAnimation(.easeOut(duration: 0.2)) { showChrome = false }
                    }
                } else if showChrome {
                    rearmAutoHide()
                }
            }
        }
        .compatOnChange(of: co.hasFirstFrame) { started in
            guard started else { return }
            if showChrome && !co.lastAdvanceWasAuto { rearmAutoHide() }
        }
        .task(id: "\(co.readyIndex ?? -1)|\(co.hasFirstFrame)|\(co.waitingForMedia)|\(co.transportPaused)|\(co.wantsPlayback)") {
            guard let idx = co.readyIndex, co.hasFirstFrame else {
                revealedIndex = nil
                return
            }
            if co.lastTransitionKind == .seamlessAuto {
                revealedIndex = idx
                releaseHeldIfSettled()
                return
            }
            // 1.0.47: reveal only once actually moving (or user paused), so a paused/cache-paused first frame never flashes.
            guard !co.wantsPlayback || (!co.waitingForMedia && !co.transportPaused) else { return }
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, co.readyIndex == idx, co.hasFirstFrame,
                  !co.wantsPlayback || (!co.waitingForMedia && !co.transportPaused) else { return }
            revealedIndex = idx
            releaseHeldIfSettled()
        }
        .task(id: "\(co.current ?? -1)|\(currentIsLoadingOrBuffering)") {
            guard currentIsLoadingOrBuffering else {
                showLoadingSpinner = false
                return
            }
            if !showLoadingSpinner, co.readyIndex == co.current {
                // 280 ms anti-flash only for mid-playback rebuffering; initial load shows poster+spinner at once (1.0.47).
                try? await Task.sleep(for: .milliseconds(280))
            }
            if !Task.isCancelled, currentIsLoadingOrBuffering {
                showLoadingSpinner = true
            }
        }
        
        .compatOnChange(of: landscape) { l in if !l { locked = false }; panel = nil }
        .sheet(item: $verifyTarget) { t in
            SiteVerifySheet(target: t) {
                if let pid = t.source.pluginID { PluginVerifyHost.shared.clearCooldown(for: pid) }
                if let c = co.current { co.activate(c) }
            }
        }
        .stvLocalColorScheme(.dark)
    }

    // MARK: Layers

    private func gradients(_ full: CGSize) -> some View {
        VStack(spacing: 0) {
            LinearGradient(stops: [.init(color: .black.opacity(landscape ? 0.62 : 0.45), location: 0), .init(color: .black.opacity(landscape ? 0.30 : 0.16), location: 0.5), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
                .frame(height: landscape ? 104 : 110)
            Spacer(minLength: 0)
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(landscape ? 0.34 : 0.16), location: 0.5),
                                   .init(color: .black.opacity(landscape ? 0.62 : 0.45), location: 1)], startPoint: .top, endPoint: .bottom)
                .frame(height: landscape ? 128 : 150)
        }
        .frame(width: full.width, height: full.height)
        .allowsHitTesting(false)
    }

    /// Danmaku is laid out on the SCREEN (not the letterboxed video): full width, lanes from just under the
    /// top bar / cutout, `DanmakuRegion` decides how many fit above the bottom controls & subtitle guard.
    private func danmakuLayer(_ i: Int, full: CGSize, ins: EdgeInsets, previewActive: Bool = false) -> some View {
        let topSafe = max(stableSafeTop, ins.top)
        let effectiveArea = canShowPadSplit ? min(danmaku.area.fraction, 0.22) : danmaku.area.fraction
        let r = DanmakuRegion.compute(
            screen: full,
            safeTop: topSafe,
            safeBottom: ins.bottom,
            landscape: landscape,
            showTech: showTech,
            area: effectiveArea,
            laneHeight: DanmakuOverlay.laneHeight(danmaku),
            avoidSubtitle: danmaku.avoidSubtitle
        )
        let ep = co.episodes.indices.contains(i) ? co.episodes[i] : nil
        let vid = ep?.vid ?? ""
        let ctx = PluginDanmaku.Context(
            seriesTitle: co.detail?.title ?? series.title,
            episodeTitle: ep?.title ?? "",
            epNumber: ep?.ep ?? (i + 1),
            line: ep?.page ?? lineName,
            streamURL: co.chosen[i]?.url ?? ""
        )
        return DanmakuOverlay(
            co: co,
            seriesId: series.seriesId,
            vid: vid,
            source: co.danmakuURL[i],
            pluginID: series.source.pluginID,
            pluginContext: ctx,
            landscape: landscape,
            laneTop: r.top,
            laneCount: r.rows,
            previewActive: previewActive,
            playbackPaused: co.paused || co.waitingForMedia || co.pipActive
        )
            .onAppear { if ins.top > stableSafeTop { stableSafeTop = ins.top } }
            .compatOnChange(of: ins.top) { newTop in if newTop > stableSafeTop { stableSafeTop = newTop } }
            .frame(width: full.width, height: full.height)
            .allowsHitTesting(false)
            .overlay(alignment: .topLeading) {
                // Invisible marker so UI tests can check the lane region (top / rows / bottom limit).
                Color.clear.frame(width: full.width, height: max(1, CGFloat(r.rows) * DanmakuOverlay.laneHeight(danmaku)))
                    .offset(y: r.top - DanmakuOverlay.laneHeight(danmaku) / 2)
                    .accessibilityElement().accessibilityIdentifier("player.danmaku.region")
                    .accessibilityValue("top=\(Int(r.top)) rows=\(r.rows) limit=\(Int(r.bottomLimit))")
                    .allowsHitTesting(false)
            }
    }

    // MARK: Episode feed

    @ViewBuilder
    private func episodeFeed(_ full: CGSize) -> some View {
        let isScrollDisabled = locked || speedMode || scrubbing || co.pipActive || panel != nil || adjuster.hud != nil
        if #available(iOS 18.0, *) {
            EpisodeFeed18(
                count: co.episodes.count,
                current: co.current,
                pageSize: full,
                feed: feed,
                isScrollDisabled: isScrollDisabled,
                feedSettled: $feedSettled,
                onSelect: { co.select($0) },
                onSettledCheck: { releaseHeldIfSettled() }
            ) { i in
                stage(i)
            }
            .compatOnChange(of: co.readyIndex) { releaseHeldIfSettled() }
        } else {
            GeometryReader { geo in
                let pageH = max(1, geo.size.height)
                ZStack {
                    if let cur = co.current, co.episodes.indices.contains(cur) {
                        stage(cur)
                            .frame(width: geo.size.width, height: pageH)
                    }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { val in
                            guard !isScrollDisabled,
                                  PlayerAdjuster.zone(x: val.startLocation.x, width: geo.size.width, landscape: landscape, edge: edgeBackWidth) == nil,
                                  abs(val.translation.height) > abs(val.translation.width) else { return }
                            feedSettled = false
                            feed.y = CGFloat(co.current ?? 0) * pageH - val.translation.height
                        }
                        .onEnded { val in
                            guard !isScrollDisabled else { return }
                            let cur = co.current ?? 0
                            let threshold = min(90, pageH * 0.18)
                            var next = cur
                            if val.translation.height < -threshold, cur + 1 < co.episodes.count {
                                next = cur + 1
                            } else if val.translation.height > threshold, cur > 0 {
                                next = cur - 1
                            }
                            if next != cur { co.select(next) }
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                feed.y = CGFloat(next) * pageH
                            }
                            feedSettled = true
                            releaseHeldIfSettled()
                        }
                )
                .onAppear {
                    if let cur = co.current { feed.y = CGFloat(cur) * pageH }
                }
                .compatOnChange(of: pageH) { h in
                    if let cur = co.current, feedSettled { feed.y = CGFloat(cur) * h }
                }
                .compatOnChange(of: co.current) { new in
                    if let new {
                        feed.y = CGFloat(new) * pageH
                        if co.episodes.indices.contains(new),
                           EpisodeSwitchOverlayPolicy.shouldShowEpisodeToast(
                               isIOS18OrNewer: false,
                               isLive: co.isLive,
                               isChannelList: co.channelList,
                               isAutoAdvance: co.lastAdvanceWasAuto,
                               hideEpisodeToast: hideEpisodeToast
                           ) {
                            showOSD("第\(displayEp(new))集", revealChrome: EpisodeSwitchOverlayPolicy.revealChromeOnEpisodeToast)
                        }
                    }
                }
                .compatOnChange(of: co.readyIndex) { releaseHeldIfSettled() }
                .accessibilityIdentifier("player.feed")
                .accessibilityValue(feedSettled ? "idle" : "scrolling")
            }
        }
    }

    /// Right-hand frameless smoked-glass drawer for 9:16 short dramas on landscape iPad (Ambient Glass Stage).
    private var padSplitDrawer: some View {
        let ranges = EpisodeGroups.ranges(total: co.episodes.count)
        let curIdx = co.current ?? 0
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(co.detail?.title ?? series.title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if co.episodes.count > 1 {
                        Text("第 \(curIdx + 1) / \(co.episodes.count) 集")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.56))
                    }
                }
                Spacer(minLength: 4)
                Button { withAnimation(.compatSnappy) { padDrawerOpen = false } } label: {
                    Image(systemName: "sidebar.trailing")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(width: 34, height: 34)
                        .liquidGlass(Circle(), tone: .clear, interactive: true, onMedia: true)
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("收起侧栏")
            }
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            EpisodePickerSheet(episodes: co.episodes, ranges: ranges, current: curIdx) { i in
                co.select(i)
            }
            .frame(maxHeight: .infinity)
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            PlayerDecodeSummary(telemetry: co.telemetry, engine: co.engineKind)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 18)
        .background {
            ZStack {
                Color(red: 0.067, green: 0.075, blue: 0.090).opacity(0.92)
                if !series.cover.isEmpty {
                    CoverBackdrop(url: series.cover).opacity(0.14)
                }
            }
            .ignoresSafeArea()
        }
        .overlay(alignment: .leading) { Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1) }
    }

    /// Drop the previous episode's still once the new one has rendered frame 0 and the page has stopped moving.
    private func releaseHeldIfSettled() {
        guard co.heldFrame != nil, co.hasFirstFrame, !co.waitingForMedia, co.recoveringIndex == nil, let r = revealedIndex, r == co.current, feedSettled else { return }
        co.releaseHeldFrame()
    }
    @State private var feedSettled = true
    @State private var showLoadingSpinner = false
    /// True while the current episode is resolving, waiting for its real first frame, or rebuffering mid-playback.
    private var currentIsLoadingOrBuffering: Bool {
        guard let cur = co.current, co.errors[cur] == nil else { return false }
        if co.readyIndex != cur { return true }
        if co.paused { return false }
        // Recovering / stall self-pause are buffering too (1.0.52b), even
        // when the engine's waiting flag has already flipped false.
        return !co.hasFirstFrame || co.waitingForMedia || co.recoveringIndex == cur
            || (co.transportPaused && co.wantsPlayback)
    }
    /// Trails `co.hasFirstFrame` by ~90 ms so MPVMetalLayer / AVPlayerLayer presents frame 0 before
    /// the pre-decoded `firstFrames[i]` cover lifts, preventing any 1-frame black flash.
    @State private var revealedIndex: Int?

    /// The single in-window video layer: PiP source across paging, rotation and buffering.
    @ViewBuilder private var videoLayer: some View {
        let layer = PlayerLayerView(coordinator: co, fill: fillScreen, engine: co.engineKind).accessibilityElement(children: .contain)
        if suppliedDetail == nil {
            layer.accessibilityIdentifier("player.video").accessibilityValue(fillScreen ? "fill" : "fit")
        } else {
            layer.accessibilityIdentifier("novel.media.status").modifier(PlayerClockValue(clock: co.clock))
        }
    }

    private var danmakuAvailable: Bool {
        if series.source == .hongguo { return true }
        if co.current.flatMap { co.danmakuURL[$0] } != nil { return true }
        if let p = series.source.pluginID {
            let vid = co.current.flatMap { co.episodes.indices.contains($0) ? co.episodes[$0].vid : nil } ?? ""
            if PluginDanmaku.isCapable(pluginID: p, seriesId: series.seriesId, vid: vid) { return true }
        }
        return false
    }

    private func stage(_ i: Int) -> some View {
        ZStack {
            if revealedIndex != i {
                if co.recoveringIndex == i {
                    // Same-episode recovery/buffering (1.0.45): frozen frame
                    // (held overlay) + spinner. The poster is only for a
                    // true episode-change first load — never here; with no
                    // frozen frame yet, black + spinner, not the cover.
                    if co.heldFrame?.index == i {
                        Color.clear
                    } else {
                        // No frozen frame yet: show the video surface itself
                        // + buffering, never the poster (user, 1.0.47).
                        Color.clear
                    }
                } else if let frame = co.firstFrames[i], co.errors[i] == nil {
                    // Douyin-style: show the pre-decoded first video frame of episode `i` while swiping in
                    // and during the ~90 ms render handoff, so switching never flashes a poster cover or black.
                    Color.black
                    Image(uiImage: frame)
                        .resizable()
                        .aspectRatio(contentMode: fillScreen ? .fill : .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .allowsHitTesting(false)
                } else if (i == co.heldFrame?.index || i == co.current || feedSettled) && co.errors[i] == nil {
                    // 1.0.47: no poster cover while loading/buffering — current/frozen picture only.
                    // When settled, never paint an opaque black sheet over the live video surface even if
                    // iOS ScrollPosition briefly lags behind an auto-next episode index.
                    Color.clear
                } else {
                    Color.black.allowsHitTesting(false)
                }
            }
            PlayerTouchCatcher(
                // Paused counts as ready for double-tap (1.0.55): during
                // stall/recovery readyIndex can be nil, and gating the
                // middle double-tap on it silently degraded resume taps
                // to chrome flashes. Side seeks stay guarded in seek().
                playbackReady: co.readyIndex == i || co.paused, edgeBackWidth: edgeBackWidth, speedMode: speedMode, locked: locked,
                speedEnabled: !co.isLive,
                onTap: handleTap,
                onDoubleTap: handleDoubleTap,
                onSpeedBegan: enterSpeedMode,
                onSpeedChanged: handleSpeedTranslation,
                onSpeedEnded: endSpeedMode,
                landscape: landscape,
                onAdjustBegan: { adjuster.begin($0) },
                onAdjustChanged: { adjuster.change($0, fraction: $1) },
                onAdjustEnded: { adjuster.end() },
                onPinchFill: { fill in
                    guard fill != fillScreen else { return }
                    withAnimation(.easeInOut(duration: 0.25)) { fillScreen = fill }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showOSD(fill ? "画面：铺满全屏" : "画面：完整自适应")
                }
            )
            if co.readyIndex != i, let error = co.errors[i] {
                PlayerErrorCard(message: error, canVerify: co.verifyTargets[i] != nil,
                                hasLines: co.lines.count > 1 || (co.streams[i]?.count ?? 0) > 1,
                                onVerify: { verifyTarget = co.verifyTargets[i] },
                                onLines: { toggle(.quality) },
                                onRetry: { co.retry(i) })
            } else if i == co.current, showLoadingSpinner,
                      !(co.isLive && controlsVisible && !centerSuppressed && co.readyIndex == i && !scrubbing && panel == nil) {
                let loadingText: String = {
                    if co.isLive { return co.readyIndex != i ? "正在连接" : "正在缓冲…" }
                    if co.recoveringIndex == i { return "正在缓冲…" }
                    if co.readyIndex != i { return "正在缓冲…" }
                    return co.hasFirstFrame ? "正在缓冲…" : "正在加载视频…"
                }()
                PlayerLoading(text: loadingText).allowsHitTesting(false).accessibilityIdentifier("player.loading")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var controlsVisible: Bool {
        !speedMode && (showChrome || scrubbing || panel != nil || voiceOver)
    }

    // MARK: Chrome

    /// Dim factor for everything but the progress bar while scrubbing (design: 28 %).
    private var dim: Double { scrubbing ? 0.28 : 1 }

    /// `chrome`: auto-hiding controls (top bar, meta row, timeline, icon row) are shown.
    /// `interactive`: the expanded scrubber accepts scrubbing when chrome is visible and unlocked.
    @ViewBuilder private func controls(_ full: CGSize, ins: EdgeInsets, chrome: Bool, interactive: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            if landscape { landscapeControls(full, ins: ins, chrome: chrome, interactive: interactive) }
            else { portraitControls(full, ins: ins, chrome: chrome, interactive: interactive) }
        }
    }

    private func exitPlayer() {
        UIApplication.shared.isIdleTimerDisabled = false
        StatusBarGate.shared.release(owner: statusBarOwner, animated: false)
        adjuster.restoreBrightness()
        // Dismiss first, tear down after the pop/rotation transition:
        // teardown synchronously saves progress, flushes the library,
        // stops both engines (MPV shutdown can block on its video queue)
        // and releases every prefetch token — running it before dismiss
        // froze the back tap, worst from landscape (1.0.51 fix).
        // onDisappear schedules the same deferred teardown; the
        // coordinator's own guard makes the second call a no-op.
        dismiss()
        OrientationGate.lockPortrait()
        co.scheduleTeardown("exitPlayer")
    }

    private func portraitControls(_ full: CGSize, ins: EdgeInsets, chrome: Bool, interactive: Bool) -> some View {
        VStack(spacing: 0) {
            LiquidGlassGroup(spacing: 12) {
                HStack(spacing: 12) {
                    PlayerIconButton(symbol: "chevron.left", label: "返回") { exitPlayer() }
                    Spacer()
                    PlayerIconCluster {
                        PlayerClusterIcon(symbol: "airplay.video", label: "投屏") { castSheetWasPlaying = co.wantsPlayback; co.setPaused(true); showDLNA = true; if dlna.devices.isEmpty { dlna.search() } }
                            .accessibilityIdentifier("player.airplay")
                        PlayerClusterIcon(symbol: "pip.enter", label: "画中画") { panel = nil; co.togglePiP() }
                            .disabled(!co.pipPossible).opacity(co.pipPossible ? 1 : 0.5)
                            .accessibilityIdentifier("player.pip")
                        if suppliedDetail == nil { favoriteIcon }
                        PlayerClusterIcon(symbol: "ellipsis", label: "更多", tint: panel == .more ? PlayerPalette.signal : .white) { toggle(.more) }
                            .accessibilityIdentifier("player.more")
                    }
                }
            }
            .padding(.leading, max(16, ins.leading))
            .padding(.trailing, max(16, ins.trailing))
            .padding(.top, ins.top)
            .opacity(dim)
            .modifier(ChromeFade(on: chrome))
            if showTech {
                PlayerTechStrip(telemetry: co.telemetry).padding(.top, 14).opacity(dim).modifier(ChromeFade(on: chrome))
            }
            Spacer(minLength: 0)
            if let i = co.current, co.episodes.indices.contains(i) {
                let e = co.episodes[i]
                let epNum = displayEp(i)
                let epBadge = co.episodes.count > 1 ? "第 \(epNum)/\(co.episodes.count) 集" : "选集"
                VStack(alignment: .leading, spacing: 8) {
                    // Single airy title + inline skip-intro row (no redundant stacked metadata bars crowding the bottom)
                    HStack(alignment: .bottom, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(mainTitle(i))
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(PlayerPalette.ivory)
                                .lineLimit(1)
                                .shadow(color: .black.opacity(chrome ? 0.35 : 0.7), radius: 3)
                                .accessibilityIdentifier("player.title")
                                .accessibilityValue("第\(epNum)集")
                            Text(portraitSubline(i))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.66))
                                .lineLimit(1)
                                .accessibilityIdentifier("player.episodeInfo")
                                .accessibilityValue("第\(epNum)集")
                        }
                        Spacer(minLength: 8)
                        if co.channelList { PlayerLiveBadge(replay: co.replay != nil) }
                        else { skipIntroButton }
                    }
                    .opacity(scrubbing ? 0 : (panel != nil ? 0.35 : 1))
                    .modifier(ChromeFade(on: chrome, keepAccessible: true))

                    if co.isLive {
                        PlayerProgramLine(series: series, channel: e)
                            .frame(height: 26)
                            .opacity(panel != nil ? 0.35 : 1)
                            .allowsHitTesting(interactive)
                    } else {
                        PlayerTimelineV3(co: co, scrubbing: $scrubbing, onInteract: flashChrome)
                            .opacity(panel != nil ? 0.35 : 1)
                            .shadow(color: .black.opacity(chrome ? 0 : 0.6), radius: 2)
                            .allowsHitTesting(interactive && co.readyIndex == i)
                    }

                    PlayerPortraitDock(
                        paused: co.paused,
                        episodeBadge: epBadge,
                        episodesActive: panel == .episodes,
                        rateLabel: SpeedPopover.shortLabel(co.playbackRate),
                        rateAccented: abs(co.playbackRate - 1.0) >= 0.01,
                        rateActive: panel == .rates,
                        danmakuAvailable: danmakuAvailable,
                        danmakuEnabled: danmaku.enabled,
                        isLive: co.isLive,
                        liveChannelsTitle: "频道",
                        liveGuideActive: panel == .guide,
                        onPlayPause: { co.togglePause(); flashChrome() },
                        onEpisodes: { toggle(.episodes) },
                        onRateOrGuide: {
                            if co.isLive { toggle(.guide) }
                            else { toggle(.rates) }
                        },
                        onDanmakuOrQuality: {
                            if co.isLive { toggle(.quality) }
                            else {
                                guard danmakuAvailable else { showOSD("当前片源不支持弹幕"); return }
                                danmaku.enabled.toggle(); flashChrome()
                            }
                        },
                        onFullscreen: { OrientationGate.enterLandscape(); flashChrome() }
                    )
                    .opacity(dim)
                    .modifier(ChromeFade(on: chrome))
                }
                .padding(.leading, max(18, ins.leading))
                .padding(.trailing, max(18, ins.trailing))
                .padding(.bottom, max(10, ins.bottom))
            }
        }
        .foregroundStyle(.white)
        .frame(width: full.width, height: full.height)
        .modifier(ChromeFade(on: chrome))
    }

    private func displayEp(_ i: Int) -> Int {
        guard co.episodes.indices.contains(i) else { return i + 1 }
        if !co.channelList, suppliedDetail == nil,
           let first = co.episodes.first?.ep, let last = co.episodes.last?.ep,
           first > 1, last > co.episodes.count {
            return i + 1
        }
        let raw = co.episodes[i].ep
        return raw > 0 ? raw : i + 1
    }

    private func displayEpTitle(_ i: Int) -> String {
        let e = co.episodes[i]
        let epNum = displayEp(i)
        let t = e.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "第 \(epNum) 集 / 共 \(co.episodes.count) 集" }
        // Guard against cached/upstream cumulative numeric titles like "第161集" in multi-season dramas.
        let core = t.replacingOccurrences(of: "第", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " 集话話回期章EePp."))
        if let n = Int(core), n != epNum {
            return "第\(epNum)集"
        }
        return t
    }

    private func portraitSubline(_ i: Int) -> String {
        let e = co.episodes[i]
        if co.channelList {
            return [e.page ?? "", liveSourceLabel(i)].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if suppliedDetail != nil { return "第 \(e.ep) 章 · " + e.title }
        var parts: [String] = []
        if !shortFixture { parts.append(series.source.label) }
        if !lineName.isEmpty { parts.append(lineName) }
        if let tag = seasonTag { parts.append(tag) }
        if co.episodes.count > 1 {
            parts.append(displayEpTitle(i))
        } else if let q = qualityTag {
            parts.append(q)
        }
        return parts.joined(separator: " · ")
    }

    private func mainTitle(_ i: Int) -> String {
        if let r = co.replay { return r.title }
        return co.channelList ? co.episodes[i].title : (co.detail?.title ?? series.title)
    }

    @ViewBuilder private var favoriteIcon: some View {
        if co.channelList {
            if let i = co.current, co.episodes.indices.contains(i) {
                let on = LiveHooks.isFavorite(co.episodes[i])
                PlayerClusterIcon(symbol: on ? "star.fill" : "star", label: on ? "取消收藏" : "收藏", tint: on ? STVTheme.accentWarm : .white) {
                    LiveHooks.toggleFavorite(co.episodes[i])
                    favoriteTick += 1
                    flashChrome()
                }
                .id(favoriteTick)
            }
        } else {
            let on = library.isFavorite(series)
            PlayerClusterIcon(symbol: on ? "heart.fill" : "heart", label: on ? "取消收藏" : "收藏", tint: on ? STVTheme.favorite : .white) {
                library.toggleFavorite(series); flashChrome()
            }
        }
    }

    /// Title + episode sit beside 返回; tech line, 连播 switch, lock and exit on the right; full-width progress row, then
    /// 跳过片头 on the left and the labelled glass chips on the right. Hidden completely in immersive playback.
    private func landscapeControls(_ full: CGSize, ins: EdgeInsets, chrome: Bool, interactive: Bool) -> some View {
        let leadSide = layoutMetrics.isTabletCanvas ? max(ins.leading + 12, 24) : (max(ins.leading, ins.trailing, 64) + 2)
        let trailSide = layoutMetrics.isTabletCanvas ? max(ins.trailing + 12, 24) : (max(ins.leading, ins.trailing, 64) + 2)
        return VStack(spacing: 0) {
            // Landscape status bar (1.0.54): time centered, network
            // left, battery right; follows chrome via the enclosing
            // ChromeFade, monitors run only while visible.
            PlayerLandscapeStatusBar(visible: chrome)
                .padding(.leading, max(ins.leading, 24))
                .padding(.trailing, max(ins.trailing, 24))
                .padding(.top, 6)
                .opacity(dim)
            LiquidGlassGroup(spacing: 10) {
                HStack(spacing: 10) {
                    PlayerIconButton(symbol: "chevron.left", label: "返回") { exitPlayer() }
                        .opacity(dim).modifier(ChromeFade(on: chrome))
                    if let i = co.current, co.episodes.indices.contains(i) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(mainTitle(i))
                                .font(.system(size: 16, weight: .bold)).lineLimit(1)
                                .accessibilityIdentifier("player.title")
                                .accessibilityValue("第\(co.episodes[i].ep)集")
                            Group {
                                if co.isLive { PlayerProgramLine(series: series, channel: co.episodes[i]) }
                                else { Text(landSubline(i)).font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)).lineLimit(1) }
                            }
                            .accessibilityIdentifier("player.episodeInfo")
                            .accessibilityValue("第\(co.episodes[i].ep)集")
                        }
                        .shadow(color: .black.opacity(chrome ? 0 : 0.7), radius: 3)
                        .opacity(scrubbing ? 0.28 : 1)
                        .padding(.leading, 4)
                        .layoutPriority(1)
                    }
                    Spacer(minLength: 12)
                    Group {
                        if showTech { PlayerTechStrip(telemetry: co.telemetry, landscape: true).padding(.trailing, 4) }
                        if !co.isLive {
                            PlayerChip(action: PlayerAction(id: "player.autoNext", a11y: co.autoNext ? "关闭连播" : "开启连播", symbol: "repeat",
                                                            title: "连播", value: co.autoNext ? "开" : "关", accent: co.autoNext) {
                                co.autoNext.toggle(); showOSD(co.autoNext ? "连播：开" : "连播：关"); flashChrome()
                            })
                        }
                        PlayerIconCluster {
                            if co.channelList, suppliedDetail == nil { favoriteIcon }
                            PlayerClusterIcon(symbol: "pip.enter", label: "画中画") { panel = nil; co.togglePiP(); flashChrome() }
                                .disabled(!co.pipPossible).opacity(co.pipPossible ? 1 : 0.5)
                                .accessibilityIdentifier("player.pip")
                            PlayerClusterIcon(symbol: "lock.open", label: "锁屏") { locked = true; panel = nil; flashChrome() }
                                .accessibilityIdentifier("player.lock")
                            PlayerClusterIcon(symbol: "ellipsis", label: "更多", tint: panel == .more ? STVTheme.accent : .white) { toggle(.more) }
                                .accessibilityIdentifier("player.more")
                            if !layoutMetrics.isTabletCanvas {
                                PlayerClusterIcon(symbol: "arrow.down.right.and.arrow.up.left", label: "退出横屏") { OrientationGate.exitLandscape(reunlockAfter: !isPortraitVideo); flashChrome() }
                                    .accessibilityIdentifier("player.exitFullscreen")
                            }
                        }
                    }
                    .opacity(dim).modifier(ChromeFade(on: chrome))
                }
            }
            .frame(height: 44)
            .padding(.leading, leadSide).padding(.trailing, trailSide).padding(.top, 2)
            Spacer(minLength: 0)
            if let i = co.current, co.episodes.indices.contains(i) {
                VStack(spacing: 12) {
                    if !co.isLive {
                        PlayerTimelineV3(co: co, scrubbing: $scrubbing, onInteract: flashChrome)
                            .opacity(panel != nil ? 0.35 : 1)
                            .shadow(color: .black.opacity(chrome ? 0 : 0.6), radius: 2)
                            .allowsHitTesting(interactive && co.readyIndex == i)
                    }
                    HStack(spacing: 10) {
                        Button { co.togglePause(); flashChrome() } label: {
                            Image(systemName: co.paused ? "play.fill" : "pause.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .offset(x: co.paused ? 1 : 0)
                                .foregroundStyle(PlayerPalette.ivory)
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.12), in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                                .contentShape(Circle())
                        }
                        .buttonStyle(PressScale())
                        .accessibilityLabel(co.paused ? "播放" : "暂停")
                        .accessibilityIdentifier("player.playPause")
                        if co.channelList { PlayerLiveBadge(replay: co.replay != nil) } else { skipIntroButton }
                        Spacer(minLength: 8)
                        PlayerActionChips(actions: actions(i))
                    }
                    .opacity(dim).modifier(ChromeFade(on: chrome))
                }
                .padding(.leading, leadSide)
                .padding(.trailing, trailSide)
                .padding(.bottom, max(ins.bottom, 8) + 4)
            }
        }
        .foregroundStyle(.white)
        .frame(width: full.width, height: full.height)
        .modifier(ChromeFade(on: chrome))
    }

    private func landSubline(_ i: Int) -> String {
        let e = co.episodes[i]
        let epNum = displayEp(i)
        if suppliedDetail != nil { return "第 \(e.ep) 章 · " + e.title }
        if longForm {
            return co.episodes.count > 1 ? "S1:E\(epNum)" + (e.title.isEmpty ? "" : " · " + e.title) : (series.subtitle ?? Fmt.meta(series))
        }
        return (seasonTag.map { $0 + " · " } ?? "") + "第 \(epNum) 集 / 共 \(co.episodes.count) 集"
    }

    private var lineName: String { co.lines.indices.contains(co.lineIndex) && co.lines.count > 1 ? co.lines[co.lineIndex].name : "" }

    private func lockOnly(_ full: CGSize, ins: EdgeInsets) -> some View {
        PlayerIconButton(symbol: "lock.fill", label: "解锁") { locked = false; flashChrome() }
            .accessibilityIdentifier("player.unlock")
            .position(x: max(ins.leading, 16) + 44, y: full.height / 2)
    }

    private var moreSettingsContent: some View {
        MoreSettingsHost(telemetry: co.telemetry) { info in
            MoreSettingsPopover(
                fillScreen: fillScreen,
                sleepMode: co.sleepMode,
                autoNext: co.autoNext,
                autoNextDrama: co.autoNextDrama,
                showAutoNext: !co.isLive,
                showAutoNextDrama: !series.source.isLongVideo && !series.source.isLivePlugin && !co.channelList && suppliedDetail == nil,
                showTech: showTech,
                hideEpisodeToast: hideEpisodeToast,
                muted: muted,
                showDanmaku: danmakuAvailable,
                danmakuSummary: danmaku.summary,
                prebufferInfo: info,
                qualityLabel: co.lines.count > 1 ? "线路 · \(lineName.isEmpty ? "默认" : lineName)" : (qualityTag.map { "画质 · \($0)" } ?? "画质与线路"),
                onOpenQuality: { withAnimation(DS.panel) { panel = .quality }; flashChrome() },
                onOpenAudio: { withAnimation(DS.panel) { panel = .audio }; flashChrome() },
                onClose: { closePanel() },
                onOpenDanmaku: { withAnimation(DS.panel) { panel = .danmaku }; flashChrome() },
                onFillScreen: { fill in
                    fillScreen = fill
                    showOSD(fill ? "画面：铺满全屏" : "画面：完整自适应")
                },
                onSleep: { mode in
                    co.setSleepTimer(mode) { msg in showOSD(msg) }
                    showOSD(mode == 0 ? "定时关闭：已取消" : (mode == -1 ? "定时关闭：播完本集暂停" : "定时关闭：\(mode) 分钟后暂停"))
                },
                onAutoNext: { on in
                    co.autoNext = on
                    showOSD(on ? "自动连播：已开启" : "自动连播：已关闭")
                },
                onAutoNextDrama: { on in
                    co.autoNextDrama = on
                    showOSD(on ? "播完连刷推荐：已开启" : "播完连刷推荐：已关闭")
                },
                onToggleTech: {
                    showTech.toggle()
                    showOSD(showTech ? "技术信息：已显示" : "技术信息：已隐藏")
                },
                onHideEpisodeToast: { hide in
                    hideEpisodeToast = hide
                    if !hide { showOSD("切集集数提示：已显示") }
                },
                onToggleMute: {
                    muted.toggle()
                    co.setMuted(muted)
                    showOSD(muted ? "已静音" : "已取消静音")
                },
                onCopyTitle: {
                    UIPasteboard.general.string = co.detail?.title ?? series.title
                    closePanel()
                    showOSD("已复制剧名")
                }
            )
        }
    }

    // MARK: Caption pieces

    /// Season number: 「第N季」-style titles, else a trailing number (「…为神8」), else 1.
    static func seasonNo(_ title: String) -> Int {
        let i = SeasonParser.parse(title)
        if i.explicit { return i.number }
        let tail = String(title.reversed().prefix { $0.isASCII && $0.isNumber }.reversed())
        if (1...2).contains(tail.count), let n = Int(tail), n > 0 { return n }
        return 1
    }

    /// 季 chips, newest first (design: 第8季 · 第7季 …); titles if the numbers don't tell them apart.
    private var seasonChips: [(id: String, title: String)] {
        let nums = seasons.map { Self.seasonNo($0.title) }
        guard Set(nums).count == seasons.count else { return seasons.map { ($0.seriesId, SeasonStore.label($0, in: seasons) ?? $0.title) } }
        return zip(seasons, nums).sorted { $0.1 > $1.1 }.map { ($0.0.seriesId, "第\($0.1)季") }
    }

    private var seasonTag: String? {
        guard seasons.count > 1 else { return nil }
        let nums = seasons.map { Self.seasonNo($0.title) }
        guard Set(nums).count == seasons.count else { return nil }
        return "S\(Self.seasonNo(seasons.first { $0.seriesId == series.seriesId }?.title ?? series.title))"
    }

    private func meta(_ i: Int, skip: Bool) -> some View {
        let e = co.episodes[i]
        let epNum = displayEp(i)
        let longList = longForm
        var source: String? = shortFixture ? "本地彩条测试" : (longList && co.episodes.count > 1 ? nil : series.source.label)
        let line: String, strong: String, rest: String
        if co.channelList {
            source = nil; line = ""; strong = ""
            rest = [co.replay == nil ? "" : e.title, e.page ?? "", liveSourceLabel(i)].filter { !$0.isEmpty }.joined(separator: " · ")
        } else if suppliedDetail != nil {
            line = ""; strong = "第\(e.ep)章"; rest = " · " + e.title
        } else if longList {
            if co.episodes.count > 1 { line = ""; strong = "S1:E\(epNum)"; rest = e.title.isEmpty ? "" : " · " + e.title }
            else { line = series.subtitle ?? Fmt.meta(series); strong = ""; rest = "" }
        } else {
            line = seasonTag.map { $0 + " · " } ?? ""; strong = "第\(epNum)集"; rest = " / 共\(co.episodes.count)集"
        }
        return HStack(spacing: 8) {
            if co.channelList { PlayerLiveBadge(replay: co.replay != nil) }
            PlayerMetaRow(source: source, line: line, lineStrong: strong, rest: rest) {
                if skip && !co.channelList { skipIntroButton }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.episodeInfo")
        .accessibilityValue("第\(epNum)集")
    }

    private func liveSourceLabel(_ i: Int) -> String {
        guard let all = co.streams[i], all.count > 1, let c = co.chosen[i], let k = all.firstIndex(of: c) else { return "" }
        return "线路 \(k + 1)/\(all.count)"
    }

    private var skipIntroButton: some View {
        PlayerSkipIntro(clock: co.clock, introEnd: introEnd, ready: co.readyIndex != nil, onSkip: skipIntro)
    }

    private var introEnd: Double { series.source.isLongVideo ? 90 : 15 }
    private func skipIntro() {
        guard co.duration > 0 else { return }
        co.seek(fraction: introEnd / co.duration); showOSD("已跳过片头")
    }

    // MARK: Icon row

    private var shortFixture: Bool {
        #if DEBUG
        return series.seriesId.hasPrefix("fixture/") && ProcessInfo.processInfo.environment["STV_FX_SHORT"] == "1"
        #else
        return false
        #endif
    }
    private var longForm: Bool { series.source.isLongVideo && !shortFixture }

    private var qualityTag: String? {
        if !co.resolutionLabel.isEmpty { return co.resolutionLabel }
        if let i = co.current, let q = co.chosen[i]?.quality, !q.isEmpty { return String(q.prefix(5)) }
        return nil
    }

    /// The bottom actions, one list for both orientations and every kind of source.
    private func actions(_ i: Int) -> [PlayerAction] {
        let track = PlayerAction(id: "player.audio", a11y: "音轨与字幕", symbol: "captions.bubble", title: "音轨字幕",
                                 active: panel == .audio || panel == .subtitles) { toggle(.audio) }
        let guide = PlayerAction(id: "player.guide", a11y: "节目单", symbol: "calendar", title: "节目单", active: panel == .guide) { toggle(.guide) }
        let channels = PlayerAction(id: "player.episodes", a11y: "频道", symbol: "list.bullet", title: "频道", active: panel == .episodes) { toggle(.episodes) }
        if co.replay != nil {
            let rate = SpeedPopover.label(co.playbackRate)
            return [
                PlayerAction(id: "player.backToLive", a11y: "返回直播", symbol: "dot.radiowaves.left.and.right", title: "返回直播", accent: true) { co.backToLive(); flashChrome() },
                guide, channels,
                PlayerAction(id: "player.rate", a11y: "播放倍速 " + rate, symbol: "gauge.with.dots.needle.33percent", title: "倍速",
                             value: co.playbackRate == 1 ? "1.0×" : rate, active: panel == .rates, accent: co.playbackRate != 1) { toggle(.rates) },
                track,
            ]
        }
        if co.isLive {
            let count = co.streams[i]?.count ?? 1
            return [
                channels, guide,
                PlayerAction(id: "player.quality", a11y: "线路", symbol: "antenna.radiowaves.left.and.right", title: "线路",
                             value: count > 1 ? "\(count)" : nil, active: panel == .quality) { toggle(.quality) },
                PlayerAction(id: "player.fill", a11y: "画面比例", symbol: "aspectratio", title: "画面", value: fillScreen ? "铺满" : "适应") {
                    fillScreen.toggle(); showOSD(fillScreen ? "画面：铺满全屏" : "画面：完整自适应")
                },
                track,
            ]
        }
        let rate = SpeedPopover.label(co.playbackRate)
        let dmOK = danmakuAvailable
        return [
            PlayerAction(id: "player.episodes", a11y: "选集", symbol: "square.grid.2x2", title: "选集", active: panel == .episodes) { toggle(.episodes) },
            PlayerAction(id: "player.rate", a11y: "播放倍速 " + rate, symbol: "gauge.with.dots.needle.33percent", title: "倍速",
                         value: co.playbackRate == 1 ? "1.0×" : rate, active: panel == .rates, accent: co.playbackRate != 1) { toggle(.rates) },
            PlayerAction(id: "player.quality", a11y: "画质与播放源", symbol: "sparkles.tv", title: co.lines.count > 1 ? "线路" : "画质",
                         value: qualityTag, active: panel == .quality) { toggle(.quality) },
            PlayerAction(id: "player.danmaku", a11y: danmaku.enabled ? "关闭弹幕" : "开启弹幕", symbol: "text.bubble", title: "弹幕",
                         value: dmOK ? (danmaku.enabled ? "开" : "关") : nil, accent: dmOK && danmaku.enabled, dimmed: !dmOK) {
                guard dmOK else { showOSD("当前片源不支持弹幕"); return }
                danmaku.enabled.toggle(); flashChrome()
            },
            track,
        ]
    }

    private func toggle(_ p: PlayerPanel) {
        withAnimation(DS.panel) { panel = panel == p ? nil : p }
        flashChrome()
        if p == .quality, altSearched == nil { altSearched = false; Task { await findAltSources(); altSearched = true } }
    }

    private func closePanel() {
        withAnimation(DS.panel) { panel = nil }
        flashChrome()
    }

    // MARK: Popovers

    /// Panels that scroll fill the height they are given; the others hug their content.
    private func scrolls(_ p: PlayerPanel) -> Bool { p == .episodes || p == .danmaku || p == .more || p == .guide }

    @ViewBuilder private func popover(_ p: PlayerPanel, full: CGSize, ins: EdgeInsets) -> some View {
        let tall = co.channelList && (p == .episodes || p == .guide)
        let width: CGFloat = {
            switch p {
            case .episodes, .guide: return landscape ? (tall ? 340 : 380) : full.width - 24
            case .danmaku, .more: return landscape ? 356 : min(500, full.width - 24)
            case .rates: return landscape ? 340 : full.width - 24
            default: return landscape ? 290 : full.width - 24
            }
        }()
        let maxH: CGFloat = {
            if tall { return landscape ? full.height - 28 : full.height * 0.62 }
            if p == .danmaku { return landscape ? full.height * 0.86 : full.height * 0.48 }
            if p == .more { return landscape ? full.height * 0.84 : min(520, full.height * 0.72) }
            return landscape ? (p == .episodes ? min(300, full.height - 60) : full.height - 44 - 110)
                             : min(p == .episodes ? 392 : 440, full.height * 0.52)
        }()
        let body = popoverContent(p)
            .frame(width: width)
            .frame(maxHeight: maxH, alignment: .top)
            .fixedSize(horizontal: false, vertical: !scrolls(p))
            .playerPanel(landscape ? 26 : 30)
            .gesture(DragGesture(minimumDistance: 24).onEnded { v in if v.translation.height > 60 { closePanel() } })
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("player.popover.\(p.rawValue)")
            .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: landscape ? .trailing : .bottom)))
        if landscape {
            VStack {
                if p == .danmaku || p == .more || tall { Spacer(minLength: 0) }
                HStack { Spacer(); body }
                Spacer(minLength: 0)
            }
            .padding(.top, (scrolls(p)) ? 14 : 44)
            .padding(.bottom, (p == .danmaku || p == .more || tall) ? 14 : 0)
            .padding(.trailing, (p == .danmaku || p == .more || tall) ? max(16, ins.trailing) : 48)
            .frame(width: full.width, height: full.height)
        } else {
            VStack {
                Spacer()
                HStack {
                    if p == .danmaku || p == .more { Spacer(minLength: 0) }
                    body
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, p == .danmaku ? max(14, ins.bottom) : (max(10, ins.bottom) + 52 + 10))
            .frame(width: full.width, height: full.height)
        }
    }


    // DLNA casting control page (user 2026-12-25, like 图3): no picture,
    // big round remote — volume up/down, seek back/forward, pause centre.
    @ViewBuilder private func castingControlPage(_ full: CGSize, ins: EdgeInsets) -> some View {
        let epTitle = co.current.flatMap { co.episodes.indices.contains($0) ? co.episodes[$0].title : nil } ?? ""
        ZStack {
            Color.black
            VStack(spacing: 0) {
                HStack {
                    Button { stopCasting() } label: {
                        Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                            .frame(width: 44, height: 44).background(Circle().fill(.white.opacity(0.12)))
                    }
                    Spacer()
                    Button { showDLNA = true } label: {
                        HStack(spacing: 6) {
                            Text("换设备").font(.headline)
                            Image(systemName: "arrow.left.arrow.right")
                        }.foregroundStyle(.white)
                    }
                    Spacer()
                    Button { stopCasting() } label: {
                        Image(systemName: "power").font(.system(size: 17, weight: .semibold))
                            .frame(width: 44, height: 44).background(Circle().fill(.white.opacity(0.12)))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .padding(.top, ins.top + 10)
                Text(series.title).font(.title3.weight(.semibold)).foregroundStyle(.white)
                    .lineLimit(1).padding(.top, 28)
                if !epTitle.isEmpty {
                    Text(epTitle).font(.subheadline).foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1).padding(.top, 4)
                }
                Text(dlna.casting.map { "投屏中 · \($0.name)" } ?? "投屏中")
                    .font(.footnote).foregroundStyle(.white.opacity(0.5)).padding(.top, 6)
                if let v = dlna.volume {
                    Text("音量 \(v)").font(.footnote).foregroundStyle(.white.opacity(0.7)).padding(.top, 2)
                }
                Spacer()
                ZStack {
                    Circle().fill(.white.opacity(0.08)).frame(width: 280, height: 280)
                    VStack {
                        Button { castHaptic(); Task { await dlna.volume(by: 5) } } label: {
                            Image(systemName: "speaker.wave.2.fill").font(.system(size: 26))
                                .frame(width: 72, height: 56)
                        }
                        Spacer()
                        Button { castHaptic(); Task { await dlna.volume(by: -5) } } label: {
                            Image(systemName: "speaker.wave.1.fill").font(.system(size: 26))
                                .frame(width: 72, height: 56)
                        }
                    }.frame(height: 280)
                    HStack {
                        Button { castHaptic(); Task { await dlna.seekBy(-10) } } label: {
                            Image(systemName: "backward.fill").font(.system(size: 26))
                                .frame(width: 64, height: 72)
                        }
                        Spacer()
                        Button { castHaptic(); Task { await dlna.seekBy(10) } } label: {
                            Image(systemName: "forward.fill").font(.system(size: 26))
                                .frame(width: 64, height: 72)
                        }
                    }.frame(width: 280)
                    Button { castHaptic(); Task { await dlna.togglePause() } } label: {
                        Image(systemName: dlna.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 34))
                            .frame(width: 104, height: 104)
                            .background(Circle().fill(.white.opacity(0.12)))
                    }
                }
                .foregroundStyle(.white)
                Spacer()
                HStack {
                    Button { panel = .episodes } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "square.stack.3d.up").font(.system(size: 22))
                            Text("选集").font(.subheadline)
                        }.frame(width: 80)
                    }
                    Spacer()
                    Button {
                        if let cur = co.current, cur + 1 < co.episodes.count {
                            castSelect(cur + 1)
                        }
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "forward.end.fill").font(.system(size: 22))
                            Text("下一集").font(.subheadline)
                        }.frame(width: 80)
                    }
                    .disabled(co.current == nil || (co.current ?? 0) + 1 >= co.episodes.count)
                    .opacity(co.current == nil || (co.current ?? 0) + 1 >= co.episodes.count ? 0.35 : 1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 36)
                castProgressBar
                    .padding(.horizontal, 24)
                    .padding(.top, 10)
                    .padding(.bottom, ins.bottom + 28)
            }
            .frame(width: full.width, height: full.height)
        }
        .frame(width: full.width, height: full.height)
    }

    private func castHaptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
    }

    private var castProgressBar: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let dur = max(co.duration, 1)
            let pos = castScrub ?? min(dlna.position, dur)
            VStack(spacing: 2) {
                HStack {
                    Text(Self.castTime(pos)).font(.footnote.monospacedDigit())
                    Spacer()
                    Text(Self.castTime(dur)).font(.footnote.monospacedDigit())
                }
                .foregroundStyle(.white.opacity(0.8))
                GeometryReader { geo in
                    let f = min(1, max(0, pos / dur))
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.3)).frame(height: 4)
                        Capsule().fill(.white).frame(width: geo.size.width * f, height: 4)
                        Circle().fill(.white).frame(width: 16, height: 16)
                            .offset(x: geo.size.width * f - 8)
                    }
                    .frame(height: 28)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            castScrub = min(1, max(0, v.location.x / max(geo.size.width, 1))) * dur
                        }
                        .onEnded { v in
                            let target = min(1, max(0, v.location.x / max(geo.size.width, 1))) * dur
                            castHaptic()
                            castScrub = nil
                            Task { await dlna.seek(seconds: target) }
                        })
                }
                .frame(height: 28)
            }
        }
        .task {
            while dlna.casting != nil {
                await dlna.refreshPosition()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private static func castTime(_ s: Double) -> String {
        let t = max(0, Int(s))
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
            : String(format: "%02d:%02d", t / 60, t % 60)
    }

    /// 1.0.93: lock-screen commands drive the TV while casting.
    private func installCastRemote(active: Bool) {
        if active {
            co.castRemote = PlaybackCoordinator.CastRemote(
                isCasting: { [dlna] in dlna.casting != nil },
                isPaused: { [dlna] in dlna.isPaused },
                position: { [dlna] in dlna.position },
                play: { [dlna] in Task { await dlna.play() } },
                pause: { [dlna] in Task { await dlna.pause() } },
                seekBy: { [dlna] delta in Task { await dlna.seekBy(delta) } },
                seekTo: { [dlna] target in Task { await dlna.seek(seconds: target) } },
                next: { if let cur = co.current, cur + 1 < co.episodes.count { castSelect(cur + 1) } },
                previous: { if let cur = co.current, cur > 0 { castSelect(cur - 1) } },
                hasNext: { (co.current ?? 0) + 1 < co.episodes.count },
                hasPrevious: { (co.current ?? 0) > 0 }
            )
            co.setPaused(true) // phone silent while TV plays
            co.anchorNowPlaying(to: dlna.position)
        } else {
            co.castRemote = nil
            co.anchorNowPlaying(to: co.time)
        }
        co.registerSharedCommands()
        co.updateRemoteSkipCommandsEnabled()
        co.publishNowPlaying()
    }

    /// Switch episode while casting: keep the same TV, cast the new
    /// episode once its stream is ready instead of exiting casting.
    private func castSelect(_ idx: Int) {
        guard let dev = dlna.casting else { co.select(idx); return }
        co.select(idx)
        Task {
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if co.readyIndex == idx, let url = co.castURL {
                    await dlna.cast(to: dev, url: URL(string: url.absoluteString.replacingOccurrences(of: "master.m3u8", with: "p.m3u8")) ?? url, title: series.title, startAt: 0)
                    co.setPaused(true)
                    return
                }
            }
        }
    }

    private func stopCasting() {
        let pos = dlna.position
        Task {
            await dlna.stop()
            if co.duration > 0, pos > 0 { co.seek(fraction: min(0.999, pos / co.duration)) }
            co.setPaused(false)
        }
    }

    @ViewBuilder private func popoverContent(_ p: PlayerPanel) -> some View {
        let i = co.current ?? 0
        switch p {
        case .rates:
            SpeedPopover(current: co.playbackRate, landscape: landscape, maxRate: co.engine.maxRate, onPick: { r in
                co.lockRate(r)
                flashChrome()
            }, onClose: { closePanel() })
        case .quality:
            ScrollView {
                QualityPopover(streams: co.streams[i] ?? [], chosen: co.chosen[i], sources: sourceRows,
                               streamsTitle: co.isLive ? "线路" : longForm ? series.source.streamSectionTitle : "画质",
                               lines: co.lines, lineIndex: co.lineIndex,
                               onLine: { idx in co.selectLine(idx); closePanel() }) { s in
                    co.choose(s, for: i); closePanel()
                }
            }.scrollIndicators(.hidden)
        case .audio:
            VStack(alignment: .leading, spacing: 0) {
                TrackPopover(title: "音轨", options: co.audioOptions, selected: co.audioSelected, allowsOff: false,
                             emptyText: "当前视频只有一条音轨") { o in if let o { co.selectAudio(o) }; closePanel() }
                do {
                    Rectangle().fill(.white.opacity(0.10)).frame(height: 1).padding(.horizontal, 14)
                    TrackPopover(title: "字幕", options: co.subtitleOptions, selected: co.subtitleSelected, allowsOff: true,
                                 emptyText: "当前视频没有可选字幕") { o in co.selectSubtitle(o); closePanel() }
                }
            }
        case .subtitles:
            TrackPopover(title: "字幕", options: co.subtitleOptions, selected: co.subtitleSelected, allowsOff: true,
                         emptyText: "当前视频没有可选字幕") { o in co.selectSubtitle(o); closePanel() }
        case .guide:
            if co.episodes.indices.contains(i) {
                GuidePopover(series: series, channel: co.episodes[i], replaying: co.replay,
                             onReplay: { p, v in closePanel(); co.playReplay(p, video: v) },
                             onLive: { closePanel(); co.backToLive() })
            }
        case .episodes:
            if co.channelList {
                ChannelsPopover(series: series, channels: co.episodes, current: i) { idx in
                    if landscape { co.select(idx); flashChrome() } else { closePanel(); co.select(idx) }
                }
            } else {
                EpisodesPopover(episodes: co.episodes, current: i,
                                seasons: seasonChips, currentSeason: series.seriesId,
                                style: co.lines.count > 1 ? .titles : (longForm ? .rows : .numbers),
                                lines: co.lines, lineIndex: co.lineIndex,
                                dateLine: series.onlineTime > 0 ? Self.date(series.onlineTime) : nil,
                                onPick: { idx in closePanel(); if dlna.casting != nil { castSelect(idx) } else { co.select(idx) } },
                                onSeason: { id in
                                    guard id != series.seriesId, let s = seasons.first(where: { $0.seriesId == id }) else { return }
                                    panel = nil; onSwitchSeries(s)
                                },
                                onLine: { idx in co.selectLine(idx) })
            }
        case .danmaku:
            ScrollView {
                DanmakuSettingsSheet(
                    available: danmakuAvailable,
                    onDismiss: { closePanel() },
                    onReset: { showOSD("弹幕设置已重置") }
                )
            }
            .scrollIndicators(.hidden)
        case .more:
            ScrollView {
                moreSettingsContent
            }
            .scrollIndicators(.hidden)
        }
    }

    private static func date(_ t: Int) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy年MM月dd日"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(t)))
    }

    /// 播放源 rows: the current source, plus the same title on the other short-drama source (红果 ⇄ 黄果).
    private var sourceRows: [(title: String, detail: String, current: Bool, action: () -> Void)] {
        // 红果 ⇄ 黄果 only while 黄果 is switched on in 片源管理 (18+).
        guard series.source == .huangguo || (series.source == .hongguo && SourceGate.shared.showHuangguo) else { return [] }
        var rows: [(title: String, detail: String, current: Bool, action: () -> Void)] = [(series.source.label, "当前", true, {})]
        for s in altSources.prefix(2) {
            rows.append((s.source.label, "备用", false, { panel = nil; onSwitchSeries(s) }))
        }
        if altSources.isEmpty {
            let other: DramaSource = series.source == .hongguo ? .huangguo : .hongguo
            rows.append((other.label, altSearched == true ? "无同名剧集" : "查找中…", false, {}))
        }
        return rows
    }

    private func findAltSources() async {
        let title = co.detail?.title ?? series.title
        guard !title.isEmpty else { return }
        func norm(_ s: String) -> String { s.replacingOccurrences(of: " ", with: "").lowercased() }
        var found: [HGSeries] = []
        if series.source == .hongguo {
            if SourceGate.shared.showHuangguo, let r = try? await HuangguoClient.shared.search(title) { found = r.filter { norm($0.title) == norm(title) } }
        } else if series.source == .huangguo {
            if let r = try? await HongguoClient.shared.search(title) { found = r.items.filter { norm($0.title) == norm(title) } }
        }
        altSources = Array(found.prefix(1))
    }

    // MARK: Taps

    private func handleTap() {
        if panel != nil { closePanel(); return }
        if locked { flashChrome(); return }
        if showChrome && controlsVisible && !centerSuppressed { withAnimation(.easeOut(duration: 0.2)) { showChrome = false } }
        else { flashChrome() }
    }

    /// Double tap: left third −10 s, right third +10 s, middle play / pause.
    private func handleDoubleTap(_ x: CGFloat) {
        guard !locked else { return }
        if !co.isLive && (x < 1.0 / 3 || x > 2.0 / 3) {
            let step = x > 2.0 / 3 ? 10 : -10, now = Date()
            // Same direction within the streak window adds up: +10, +20, +30 …
            let total = (seekRun.flatMap { now.timeIntervalSince($0.at) < 0.9 && ($0.total > 0) == (step > 0) ? $0.total : nil } ?? 0) + step
            co.seek(by: Double(step))
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.easeOut(duration: 0.12)) { seekRun = (total, now) }
            flashChrome()
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                if seekRun?.at == now { withAnimation(.easeIn(duration: 0.2)) { seekRun = nil } }
            }
        }
        else { co.togglePause(); flashChrome() }
    }

    private func showOSD(_ text: String, revealChrome: Bool = true) {
        withAnimation(.easeOut(duration: 0.15)) { osd = text }
        if revealChrome { flashChrome() }
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            if osd == text { withAnimation(.easeIn(duration: 0.25)) { osd = nil } }
        }
    }

    // MARK: Speed gesture
    // Priority: edge-back (nav) > vertical page swipe > long-press speed > tap.
    // Implemented in PlayerTouchCatcher (UIKit) so ScrollView paging / interactive pop are not stolen.
    // Speed drag only runs after long-press succeeds; scrollDisabled(speedMode) then locks paging.

    private let edgeBackWidth: CGFloat = 36

    private func enterSpeedMode() {
        guard !co.isLive else { return }
        let base = co.lockedRate ?? co.playbackRate
        // Instant 2.0× boost on long-press when watching at normal/sub-2× rate; slide left/right to fine-tune.
        let boosted = base < 2.0 ? min(2.0, co.engine.maxRate) : base
        previewRate = boosted
        speedBaseIndex = PlaybackCoordinator.stepIndex(of: boosted)
        lastStepOffset = 0
        pendingLock = false
        pendingCancel = false
        withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) { speedMode = true }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if co.paused { co.togglePause() }
        co.applyRate(previewRate)
    }

    private func handleSpeedTranslation(_ translation: CGSize) {
        let dx = translation.width
        let dy = translation.height
        let absX = abs(dx)
        let absY = abs(dy)
        if absY > 56, absY > absX * 1.15 {
            if dy < -56 {
                pendingLock = true
                pendingCancel = false
            } else if dy > 56 {
                pendingCancel = true
                pendingLock = false
            }
        } else if absX > 28 {
            pendingLock = false
            pendingCancel = false
            let stepPts: CGFloat = 44
            let offset = Int((dx / stepPts).rounded(.towardZero))
            if offset != lastStepOffset {
                lastStepOffset = offset
                let top = PlaybackCoordinator.rateSteps.lastIndex { $0 <= co.engine.maxRate + 0.001 } ?? PlaybackCoordinator.rateSteps.count - 1
                let idx = max(0, min(top, speedBaseIndex + offset))
                let next = PlaybackCoordinator.rateSteps[idx]
                if next != previewRate {
                    previewRate = next
                    co.applyRate(next)
                    UISelectionFeedbackGenerator().selectionChanged()
                }
            }
        }
    }

    private func endSpeedMode() {
        defer {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                speedMode = false
                pendingLock = false
                pendingCancel = false
            }
        }
        if pendingCancel {
            co.unlockRate()
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        if pendingLock {
            co.lockRate(previewRate)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            return
        }
        co.restoreLockedOrNormal()
    }

    private func flashChrome() {
        centerSuppressed = false
        showChrome = true
        lastInteraction = Date()
    }

    private func rearmAutoHide() { lastInteraction = Date() }

    private func load() async {
        do {
            let d: HGSeriesDetail
            if let suppliedDetail { d = suppliedDetail } else { d = try await Catalog.detail(series) }
            try Task.checkCancellation()
            loadError = nil
            guard !d.episodes.isEmpty else { throw ProviderError.upstream(d.isLive ? "这个直播源没有频道" : "暂无可播放分集") }
            if d.isLive || series.source.isLivePlugin {
                var liveDetail = d
                liveDetail.isLive = true
                co.detail = liveDetail
                co.adoptPreferredLine()
                let eps = co.episodes
                let last = LiveHooks.lastChannel(series)?.index(in: eps)
                co.select(min(max(0, startIndex ?? last ?? 0), max(0, eps.count - 1)))
                flashChrome()
                return
            }
            let start = min(max(0, startIndex ?? (shortFixture ? Int(ProcessInfo.processInfo.environment["STV_FX_START"] ?? "") : nil) ?? library.progress(for: series)?.episodeIndex ?? 0), d.episodes.count - 1)
            co.detail = d
            co.adoptPreferredLine()
            co.select(min(start, max(0, co.episodes.count - 1)))
            flashChrome()
            if suppliedDetail == nil { seasons = await SeasonStore.seasons(for: d, series: series) }
        } catch { if !Task.isCancelled { loadError = error } }
    }

    /// DEBUG / screenshot hooks (design-v3 state shots):
    /// STV_PANEL=episodes|rates|quality|audio|subtitles|osd, STV_PANEL_DELAY, STV_PAUSE=1, STV_HIDE_CHROME=1,
    /// STV_LANDSCAPE=1, STV_FILL=1, STV_KEEP_CHROME=1.
    private func screenshotHooks() async {
        let env = ProcessInfo.processInfo.environment
        if let v = env["STV_FILL"] { fillScreen = v == "1" }
        if env["STV_KEEP_CHROME"] == "1" { noAutoHide = true }
        #if DEBUG
        if let a = env["STV_ADJUST"], !a.isEmpty {
            try? await Task.sleep(for: .seconds(6))
            let parts = a.split(separator: ":"); let side: AdjustSide = parts.first == "volume" ? .volume : .brightness
            adjuster.begin(side); adjuster.change(side, fraction: (Double(parts.last ?? "") ?? 0.5) - (adjuster.hud?.value ?? 0))
        }
        #endif
        let wantsState = env["STV_PANEL"] != nil || env["STV_PAUSE"] == "1" || env["STV_HIDE_CHROME"] == "1" || env["STV_LANDSCAPE"] == "1"
            || env["STV_SEEK"] != nil
        guard wantsState else { return }
        if let t = Double(env["STV_SEEK"] ?? "") {
            for _ in 0..<80 where co.duration <= 0 || co.readyIndex == nil { try? await Task.sleep(for: .milliseconds(250)) }
            if co.duration > 0 { co.seek(fraction: t / co.duration) }
        }
        try? await Task.sleep(for: .seconds(Double(env["STV_PANEL_DELAY"] ?? "") ?? 8))
        if env["STV_LANDSCAPE"] == "1" { OrientationGate.enterLandscape(); try? await Task.sleep(for: .seconds(1.5)) }
        if env["STV_PAUSE"] == "1", !co.paused { co.togglePause() }
        if env["STV_HIDE_CHROME"] == "1" { noAutoHide = false; withAnimation { showChrome = false }; return }
        flashChrome()
        if let p = env["STV_PANEL"], !p.isEmpty {
            if p == "osd" { showOSD(env["STV_OSD"] ?? "画面：铺满全屏") }
            else if let panelKind = PlayerPanel(rawValue: p) { toggle(panelKind) }
        }
    }
}


// MARK: - Landscape status bar (1.0.54)

/// Self-drawn status bar for landscape playback: the system bar stays
/// hidden in landscape (StatusBarGate), so time (center), network
/// (left) and battery (right) are rendered here, following the
/// controls' chrome visibility via the enclosing ChromeFade.
struct PlayerLandscapeStatusBar: View {
    let visible: Bool
    @StateObject private var model = PlayerStatusBarModel()

    var body: some View {
        ZStack {
            HStack(spacing: 6) {
                Image(systemName: model.networkSymbol)
                    .font(.system(size: 13, weight: .semibold))
                if let label = model.networkLabel {
                    Text(label).font(.system(size: 12, weight: .semibold))
                }
                Spacer(minLength: 0)
                if let pct = model.batteryPercent {
                    Text("\(pct)%").font(.system(size: 12, weight: .semibold))
                }
                Image(systemName: model.batterySymbol)
                    .font(.system(size: 15, weight: .regular))
            }
            Text(model.timeText)
                .font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.55), radius: 2)
        .frame(height: 20)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { model.setActive(visible) }
        .onDisappear { model.setActive(false) }
        .compatOnChange(of: visible) { model.setActive($0) }
    }
}

@MainActor
final class PlayerStatusBarModel: ObservableObject {
    @Published private(set) var timeText = ""
    @Published private(set) var networkSymbol = "wifi.slash"
    @Published private(set) var networkLabel: String?
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var batterySymbol = "battery.100"

    private var timer: Timer?
    private var monitor: NWPathMonitor?
    private var batteryObservers: [NSObjectProtocol] = []
    private var active = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    func setActive(_ on: Bool) {
        guard on != active else { if on { refresh() }; return }
        active = on
        if on {
            UIDevice.current.isBatteryMonitoringEnabled = true
            refresh()
            let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshTime(); self?.refreshRadioLabel() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
            let center = NotificationCenter.default
            for name in [UIDevice.batteryLevelDidChangeNotification,
                         UIDevice.batteryStateDidChangeNotification] {
                batteryObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshBattery() }
                })
            }
            let m = NWPathMonitor()
            m.pathUpdateHandler = { [weak self] path in
                // 1.0.55: availableInterfaces.first is often .other
                // (VPN/utun) on a Wi-Fi phone, which rendered a globe.
                // Ask the path which interface types it actually uses,
                // in Wi-Fi > cellular > wired priority.
                let status = path.status
                let usesWiFi = path.usesInterfaceType(.wifi)
                let usesCellular = path.usesInterfaceType(.cellular)
                let usesWired = path.usesInterfaceType(.wiredEthernet)
                Task { @MainActor [weak self] in
                    self?.applyNetwork(status: status, usesWiFi: usesWiFi,
                                       usesCellular: usesCellular, usesWired: usesWired)
                }
            }
            m.start(queue: DispatchQueue(label: "stv.player.statusbar.net"))
            monitor = m
        } else {
            timer?.invalidate()
            timer = nil
            monitor?.cancel()
            monitor = nil
            for o in batteryObservers { NotificationCenter.default.removeObserver(o) }
            batteryObservers = []
        }
    }

    private func refresh() {
        refreshTime()
        refreshBattery()
    }

    private func refreshTime() {
        timeText = Self.timeFormatter.string(from: Date())
    }

    private func refreshBattery() {
        let device = UIDevice.current
        let level = device.batteryLevel
        if level >= 0 {
            batteryPercent = Int((level * 100).rounded())
        } else {
            batteryPercent = nil
        }
        if device.batteryState == .charging || device.batteryState == .full {
            batterySymbol = "battery.100.bolt"
        } else if level < 0 {
            batterySymbol = "battery.100"
        } else if level >= 0.875 {
            batterySymbol = "battery.100"
        } else if level >= 0.625 {
            batterySymbol = "battery.75"
        } else if level >= 0.375 {
            batterySymbol = "battery.50"
        } else if level >= 0.125 {
            batterySymbol = "battery.25"
        } else {
            batterySymbol = "battery.0"
        }
    }

    /// 1.0.56: actual radio generation (5G/4G/...) instead of 蜂窝.
    /// Dual SIM: prefer the current data service.
    private static func radioAccessLabel() -> String? {
        let info = CTTelephonyNetworkInfo()
        let techs = info.serviceCurrentRadioAccessTechnology ?? [:]
        var tech: String?
        if let dataID = info.dataServiceIdentifier, let t = techs[dataID] {
            tech = t
        } else {
            tech = techs.values.first
        }
        guard let tech else { return nil }
        switch tech {
        case CTRadioAccessTechnologyNR, CTRadioAccessTechnologyNRNSA:
            return "5G"
        case CTRadioAccessTechnologyLTE:
            return "4G"
        case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA,
             CTRadioAccessTechnologyHSUPA, CTRadioAccessTechnologyCDMA1x,
             CTRadioAccessTechnologyCDMAEVDORev0, CTRadioAccessTechnologyCDMAEVDORevA,
             CTRadioAccessTechnologyCDMAEVDORevB, CTRadioAccessTechnologyeHRPD:
            return "3G"
        case CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyEdge:
            return "2G"
        default:
            return nil
        }
    }

    private func refreshRadioLabel() {
        guard networkSymbol == "antenna.radiowaves.left.and.right" else { return }
        networkLabel = Self.radioAccessLabel()
    }

    private func applyNetwork(status: NWPath.Status, usesWiFi: Bool,
                              usesCellular: Bool, usesWired: Bool) {
        guard status == .satisfied else {
            networkSymbol = "wifi.slash"
            networkLabel = "无网络"
            return
        }
        if usesWiFi {
            networkSymbol = "wifi"
            networkLabel = nil
        } else if usesCellular {
            networkSymbol = "antenna.radiowaves.left.and.right"
            networkLabel = Self.radioAccessLabel()
        } else if usesWired {
            networkSymbol = "cable.connector"
            networkLabel = nil
        } else {
            // Satisfied path over an unclassified interface (e.g. VPN
            // tunnel with no typed underlay reported): keep the globe
            // rather than claiming Wi-Fi/cellular we cannot prove.
            networkSymbol = "globe"
            networkLabel = nil
        }
    }
}
