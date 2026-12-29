import SwiftUI

// MARK: - Continuity Matched Geometry Helper (Mini Bar <-> Full Player)

private struct MusicContinuityMatch: ViewModifier {
    let id: String
    let namespace: Namespace.ID?
    var properties: MatchedGeometryProperties = .frame
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        if let namespace, !reduceMotion {
            content.matchedGeometryEffect(id: id, in: namespace, properties: properties)
        } else {
            content
        }
    }
}

private extension View {
    func musicContinuityMatch(_ id: String, in namespace: Namespace.ID?, properties: MatchedGeometryProperties = .frame) -> some View {
        modifier(MusicContinuityMatch(id: id, namespace: namespace, properties: properties))
    }
}

// MARK: - Coda Floating Liquid Glass Mini Player Bar (iPhone 52pt Capsule / iPad 64pt Docked Glass Bar)

private struct MiniBarChromeModifier: ViewModifier {
    let embedded: Bool
    let concentric: Bool
    @ViewBuilder
    func body(content: Content) -> some View {
        if embedded {
            content.onGlassSurface(true)
        } else if concentric {
            content
                .ymDockSurface(Capsule(style: .continuous))
                .codaConcentricCapsuleContainer()
        } else {
            content.ymDockSurface(Capsule(style: .continuous))
        }
    }
}

struct MusicMiniPlayerBar: View {
    var playerNS: Namespace.ID? = nil
    /// True when hosted inside iOS 26+ `.tabViewBottomAccessory`: skip outer glass capsule to avoid glass-on-glass.
    var embeddedInTabAccessory: Bool = false
    @ObservedObject private var player = MusicPlayerEngine.shared
    @ObservedObject private var store = MusicStore.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutMetrics) private var layout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragX: CGFloat = 0

    var body: some View {
        if let track = player.currentTrack, !player.miniBarDismissed {
            if layout.useRail {
                iPadDockedBar(track: track)
            } else {
                phoneFloatingCapsule(track: track)
            }
        }
    }

    private func phoneFloatingCapsule(track: MusicTrack) -> some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(DS.motion(DS.continuityExpand, reduce: reduceMotion)) {
                    player.showFullPlayer = true
                }
            } label: {
                HStack(spacing: 10) {
                    // Exact geometric concentricity inside 56pt Capsule (R=28):
                    // 40pt circular cover (R=20) + 8pt leading/top/bottom inset == 28pt capsule arc.
                    YMCoverImage(url: track.coverURL, isCircle: true)
                        .frame(width: 40, height: 40)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(scheme == .dark ? 0.22 : 0.45), lineWidth: 0.6)
                        )
                        .shadow(color: .black.opacity(0.16), radius: 4, y: 1)
                        .musicContinuityMatch("music.cover", in: playerNS)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(track.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(CodaTheme.fg(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .musicContinuityMatch("music.title", in: playerNS, properties: .position)
                        Text(track.artist)
                            .font(.system(size: 11.5))
                            .foregroundStyle(CodaTheme.secondary(scheme))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 2) {
                Button { player.previousTrack() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(CodaTheme.fg(scheme).opacity(0.78))
                        .frame(width: 32, height: 34)
                }
                .buttonStyle(.plain)

                if player.isLoading {
                    ProgressView().scaleEffect(0.8).tint(CodaTheme.accent).frame(width: 34, height: 34)
                } else {
                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(CodaTheme.fg(scheme))
                            .frame(width: 36, height: 36)
                    }
                    .musicContinuityMatch("music.play", in: playerNS)
                    .buttonStyle(.plain)
                }

                Button { player.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(CodaTheme.fg(scheme).opacity(0.78))
                        .frame(width: 32, height: 34)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, embeddedInTabAccessory ? 10 : 8)
        .padding(.trailing, embeddedInTabAccessory ? 10 : 8)
        .frame(height: embeddedInTabAccessory ? 48 : 56)
        .modifier(MiniBarChromeModifier(embedded: embeddedInTabAccessory, concentric: true))
        .musicContinuityMatch("music.container", in: playerNS)
        .offset(x: reduceMotion ? 0 : dragX)
        .gesture(
            DragGesture(minimumDistance: 16)
                .onChanged { v in
                    if v.translation.width < 0 { dragX = v.translation.width }
                }
                .onEnded { v in
                    if v.translation.width < -90 {
                        withAnimation(DS.motion(.easeOut(duration: 0.2), reduce: reduceMotion)) { player.dismissMiniBar() }
                        dragX = 0
                    } else if v.translation.height < -32 {
                        withAnimation(DS.motion(DS.continuityExpand, reduce: reduceMotion)) { player.showFullPlayer = true }
                        dragX = 0
                    } else {
                        withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { dragX = 0 }
                    }
                }
        )
    }

    private func iPadDockedBar(track: MusicTrack) -> some View {
        // Exact concentricity: 62pt bar (R=22) -> 10pt vertical/leading inset -> 42pt cover (R=12).
        let barInset: CGFloat = 10
        let coverRadius = CodaConcentric.inner(outer: CodaTheme.Radius.iPadBar, inset: barInset) // 12pt
        let shape = RoundedRectangle(cornerRadius: CodaTheme.Radius.iPadBar, style: .continuous)
        return HStack(spacing: 14) {
            Button {
                withAnimation(DS.motion(DS.continuityExpand, reduce: reduceMotion)) {
                    player.showFullPlayer = true
                }
            } label: {
                HStack(spacing: 12) {
                    YMCoverImage(url: track.coverURL, corner: coverRadius)
                        .frame(width: 42, height: 42)
                        .codaConcentricClip(fallback: coverRadius)
                        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                        .musicContinuityMatch("music.cover", in: playerNS)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(CodaTheme.fg(scheme))
                            .lineLimit(1)
                            .musicContinuityMatch("music.title", in: playerNS, properties: .position)
                        Text(track.artist)
                            .font(.system(size: 12))
                            .foregroundStyle(CodaTheme.secondary(scheme))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: 164, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Inline thin progress bar (Coda DockedPlayerBar signature)
            MiniBarProgressRail(clock: player.clock) { target in
                player.seek(to: target)
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: 4) {
                Button { store.toggleFavorite(track) } label: {
                    let fav = store.isFavorite(track)
                    Image(systemName: fav ? "heart.fill" : "heart")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(fav ? CodaTheme.heart : CodaTheme.secondary(scheme))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)

                Button { player.previousTrack() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(CodaTheme.fg(scheme))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)

                if player.isLoading {
                    ProgressView().scaleEffect(0.8).tint(CodaTheme.accent).frame(width: 38, height: 38)
                } else {
                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(CodaTheme.fg(scheme))
                            .frame(width: 38, height: 38)
                    }
                    .musicContinuityMatch("music.play", in: playerNS)
                    .buttonStyle(.plain)
                }

                Button { player.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(CodaTheme.fg(scheme))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(DS.motion(DS.continuityExpand, reduce: reduceMotion)) {
                        player.showFullPlayer = true
                    }
                } label: {
                    Image(systemName: "quote.bubble")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(CodaTheme.secondary(scheme))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, barInset)
        .padding(.trailing, 12)
        .frame(height: 62)
        .codaGlassSurface(shape)
        .codaConcentricContainer(radius: CodaTheme.Radius.iPadBar)
        .musicContinuityMatch("music.container", in: playerNS)
    }
}

private struct MiniBarProgressRail: View {
    @ObservedObject var clock: MusicPlaybackClock
    let onSeek: (Double) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dur = max(1, clock.duration)
        let frac = min(max(clock.currentTime / dur, 0), 1)
        VStack(spacing: 4) {
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule().fill(CodaTheme.fg(scheme).opacity(0.14))
                    Capsule().fill(CodaTheme.accent)
                        .frame(width: w * frac)
                }
                .frame(height: 4)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onEnded { v in
                            let ratio = min(max(v.location.x / w, 0), 1)
                            onSeek(ratio * dur)
                        }
                )
            }
            .frame(height: 12)

            HStack {
                Text(Self.fmt(clock.currentTime))
                Spacer()
                Text("-\(Self.fmt(max(0, dur - clock.currentTime)))")
            }
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(CodaTheme.tertiary(scheme))
        }
    }

    private static func fmt(_ s: Double) -> String {
        let i = max(0, Int(s.rounded()))
        return String(format: "%d:%02d", i / 60, i % 60)
    }
}

/// Ultra-slim 44pt music control pill shown ONLY when Novel or Manga reading menu is visible.
struct ReaderMusicMiniBar: View {
    @ObservedObject private var player = MusicPlayerEngine.shared

    var body: some View {
        if let track = player.currentTrack, !player.miniBarDismissed {
            HStack(spacing: 10) {
                Button { player.showFullPlayer = true } label: {
                    HStack(spacing: 8) {
                        YMCoverImage(url: track.coverURL, corner: 6)
                            .frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.title)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(track.artist)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)

                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(CodaTheme.accent)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)

                Button { player.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule().fill(Color.black.opacity(0.50)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.7))
            )
            .padding(.horizontal, 18)
        }
    }
}

// MARK: - Full-Screen Coda Fluid Now Playing (iPhone Portrait + iPhone Landscape Minimal + iPad Split)

struct MusicNowPlayingView: View {
    enum RightPanel: Hashable {
        case lyrics
        case queue
        case tools
    }

    enum PortraitPanel: Hashable {
        case artwork
        case lyrics
        case queue
    }

    var playerNS: Namespace.ID? = nil
    var interactiveDragProgress: Binding<CGFloat>? = nil
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutMetrics) private var layout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var player = MusicPlayerEngine.shared
    @ObservedObject private var store = MusicStore.shared
    @ObservedObject private var lxStore = LXMusicSourceStore.shared
    @ObservedObject private var fxStore = MusicFXStore.shared
    @ObservedObject private var audioRoute = MusicAudioRoute.shared

    @State private var portraitPanel: PortraitPanel = .artwork
    @State private var rightPanel: RightPanel = .lyrics
    @State private var showLandscapeControls = false
    @State private var showTranslation = true
    @State private var showRomaji = false
    @State private var showSignalSheet = false
    @State private var showEffectsSheet = false
    @State private var showAlternativesSheet = false
    @State private var showQueueSheet = false
    @State private var showSleepSheet = false
    @State private var alternatives: [MusicAlternative] = []
    @State private var loadingAlts = false
    @State private var dismissDragY: CGFloat = 0
    @State private var isDraggingDismiss = false

    private func closePlayer() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    var body: some View {
        GeometryReader { geo in
            let isSplitPad = (geo.size.width >= 760 && geo.size.width >= geo.size.height)
                || (layout.isTabletCanvas && geo.size.width >= 720)
            let isPhoneLandscape = !isSplitPad && geo.size.width >= 540 && geo.size.width > geo.size.height
            let track = player.currentTrack
            let dragThreshold = max(geo.size.height * 0.55, 220)
            let dragProgress = min(max(dismissDragY / dragThreshold, 0), 1)
            let dragScale: CGFloat = reduceMotion ? 1.0 : (1.0 - 0.16 * dragProgress)
            let dragCorner: CGFloat = (reduceMotion || dragProgress <= 0.001) ? 0 : (18 + 22 * dragProgress)

            ZStack {
                Color.black
                    .ignoresSafeArea()
                    .musicContinuityMatch("music.container", in: playerNS)

                CodaFluidNowPlayingBackdrop(
                    coverURL: track?.coverURL ?? "",
                    seed: track?.seed ?? 7,
                    dimForLyrics: (!isSplitPad && portraitPanel != .artwork) || isPhoneLandscape
                )
                .equatable()

                if let track {
                    if isSplitPad {
                        codaPadSplitStage(track: track, size: geo.size)
                    } else if isPhoneLandscape {
                        codaPhoneLandscapeMinimalStage(track: track, size: geo.size)
                    } else {
                        codaPhonePortraitStage(track: track, size: geo.size)
                    }
                } else {
                    VStack(spacing: 14) {
                        Text("暂无正在播放的歌曲")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                        Button("关闭") { closePlayer() }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 22)
                            .frame(height: 42)
                            .background(Capsule().fill(.white))
                    }
                }
            }
            .clipShape(MusicOverlayClipShape(radius: dragCorner, insets: geo.safeAreaInsets))
            .scaleEffect(dragScale)
            .offset(y: reduceMotion ? 0 : dismissDragY)
            .simultaneousGesture(
                DragGesture(minimumDistance: 14)
                    .onChanged { v in
                        guard portraitPanel == .artwork && !isSplitPad && !isPhoneLandscape else { return }
                        if !isDraggingDismiss {
                            guard v.translation.height > 0,
                                  abs(v.translation.height) > abs(v.translation.width) * 1.15 else { return }
                            isDraggingDismiss = true
                        }
                        let clampedY = max(0, v.translation.height)
                        dismissDragY = clampedY
                        interactiveDragProgress?.wrappedValue = min(max(clampedY / dragThreshold, 0), 1)
                    }
                    .onEnded { v in
                        guard isDraggingDismiss else { return }
                        isDraggingDismiss = false
                        let clampedY = max(0, v.translation.height)
                        let velocityY = v.predictedEndTranslation.height - v.translation.height
                        let shouldDismiss = clampedY > 110 || v.predictedEndTranslation.height > 190 || velocityY > 420
                        if shouldDismiss {
                            closePlayer()
                        } else {
                            let settleAnim: Animation = reduceMotion
                                ? .easeOut(duration: 0.15)
                                : .interpolatingSpring(stiffness: 260, damping: 28, initialVelocity: Double(max(-8, min(8, -velocityY / max(1, dragThreshold)))))
                            withAnimation(settleAnim) {
                                dismissDragY = 0
                                interactiveDragProgress?.wrappedValue = 0
                            }
                        }
                    }
            )
            .onDisappear {
                dismissDragY = 0
                isDraggingDismiss = false
                interactiveDragProgress?.wrappedValue = 0
            }
            .environment(\.colorScheme, .dark)
        }
        .sheet(isPresented: $showSignalSheet) {
            signalPathSheet.preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showEffectsSheet) {
            MusicEffectsSheet().preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showAlternativesSheet) {
            alternativesSheet.preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showQueueSheet) {
            queueSheet.preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSleepSheet) {
            sleepTimerSheet.preferredColorScheme(.dark)
        }
    }

    // MARK: - 1. iPad / Wide Split Stage (Coda 46% Left Control Column / 54% Right In-Place Panel)

    private func codaPadSplitStage(track: MusicTrack, size: CGSize) -> some View {
        let halfW = (size.width - 44) * 0.5
        let inset = min(64, max(28, size.width * 0.045))
        let coverSide = max(210, min(halfW - inset * 2, size.height - 340, 390))

        return VStack(spacing: 0) {
            // Centered Coda Top Grabber Handle (tap to dismiss)
            Button { closePlayer() } label: {
                Capsule()
                    .fill(Color.white.opacity(0.42))
                    .frame(width: 46, height: 5)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)

            HStack(spacing: 0) {
                // LEFT COLUMN: Cover + Metadata + Thin Scrubber + Quality Pill + 5-Btn Transport + Footer
                VStack(spacing: 0) {
                    Spacer(minLength: 8)

                    VStack(spacing: 0) {
                        YMCoverImage(url: track.coverURL, corner: min(20, max(12, coverSide * 18 / 340)))
                            .frame(width: coverSide, height: coverSide)
                            .shadow(color: .black.opacity(0.46), radius: 34, y: 18)
                            .scaleEffect(player.isPlaying ? 1.0 : 0.94)
                            .animation(DS.motion(.spring(response: 0.40, dampingFraction: 0.68), reduce: reduceMotion), value: player.isPlaying)
                            .musicContinuityMatch("music.cover", in: playerNS)
                            .onTapGesture { openAlbum(for: track) }

                        Spacer(minLength: 22).frame(maxHeight: 28)

                        // Title + Artist + Favorite/More
                        codaTrackInfoRow(track: track, titleSize: 20, artistSize: 15.5)

                        Spacer(minLength: 14).frame(maxHeight: 18)

                        // Scrubber + Centered Lossless Wave Badge
                        codaScrubberWithQuality(track: track)

                        Spacer(minLength: 16).frame(maxHeight: 22)

                        // Unboxed 5-Button Coda Transport Controls
                        codaTransportRow(playSize: 38, skipSize: 26, auxSize: 17)
                    }
                    .frame(width: coverSide)

                    Spacer(minLength: 16)

                    // Bottom Utility Footer: Output Device (left) + 3 In-Place Panel Toggles (right)
                    HStack(spacing: 8) {
                        HStack(spacing: 7) {
                            Image(systemName: audioRoute.symbolName)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white.opacity(0.84))
                            Text(audioRoute.portName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.84))
                                .lineLimit(1)
                        }
                        .overlay {
                            MusicRoutePickerButton(tint: .clear)
                                .frame(width: 120, height: 36)
                                .opacity(0.02)
                        }

                        Spacer(minLength: 6)

                        codaPanelToggle(icon: "slider.vertical.3", active: rightPanel == .tools) {
                            withAnimation(.easeInOut(duration: 0.22)) { rightPanel = .tools }
                            if alternatives.isEmpty { loadAlternatives(for: track) }
                        }
                        codaPanelToggle(icon: "list.bullet", active: rightPanel == .queue) {
                            withAnimation(.easeInOut(duration: 0.22)) { rightPanel = .queue }
                        }
                        codaPanelToggle(icon: "quote.bubble", active: rightPanel == .lyrics) {
                            withAnimation(.easeInOut(duration: 0.22)) { rightPanel = .lyrics }
                        }
                    }
                    .frame(width: coverSide, height: 44)
                    .padding(.bottom, 12)
                }
                .frame(width: halfW)

                // RIGHT COLUMN: In-Place Seamless Lyrics / Queue / Tools Panel
                VStack(spacing: 0) {
                    Group {
                        switch rightPanel {
                        case .lyrics:
                            NowPlayingLyricsHost(
                                lyricState: player.lyricState,
                                trackId: track.id,
                                trackTitle: track.title,
                                trackArtist: track.artist,
                                lyrics: player.lyrics,
                                isVisible: true,
                                isLargeSplit: true,
                                showTranslation: showTranslation,
                                showRomaji: showRomaji,
                                onToggleTranslation: { showTranslation.toggle() },
                                onToggleRomaji: { showRomaji.toggle() },
                                onCloseToCover: nil,
                                onSeek: { player.seek(to: $0) }
                            )
                        case .queue:
                            codaInlineQueuePanel
                        case .tools:
                            codaInlineToolsPanel(track: track)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                }
                .padding(.trailing, inset)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - 2. iPhone Landscape Minimal Stage (Coda `ios/landscape-player.png`: Cover Left + Big Lyrics Right)

    private func codaPhoneLandscapeMinimalStage(track: MusicTrack, size: CGSize) -> some View {
        let coverSide = max(130, min(size.height - 118, size.width * 0.34, 240))
        return VStack(spacing: 0) {
            Button { closePlayer() } label: {
                Capsule()
                    .fill(Color.white.opacity(0.46))
                    .frame(width: 56, height: 5)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 40)
            }
            .buttonStyle(.plain)

            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Spacer(minLength: 0)
                    YMCoverImage(url: track.coverURL, corner: 16)
                        .frame(width: coverSide, height: coverSide)
                        .shadow(color: .black.opacity(0.45), radius: 22, y: 12)
                        .musicContinuityMatch("music.cover", in: playerNS)
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.2)) { showLandscapeControls.toggle() }
                        }

                    codaTrackInfoRow(track: track, titleSize: 16.5, artistSize: 13.5)
                        .frame(width: coverSide)

                    if showLandscapeControls {
                        codaTransportRow(playSize: 28, skipSize: 20, auxSize: 14)
                            .frame(width: coverSide)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 28)

                NowPlayingLyricsHost(
                    lyricState: player.lyricState,
                    trackId: track.id,
                    trackTitle: track.title,
                    trackArtist: track.artist,
                    lyrics: player.lyrics,
                    isVisible: true,
                    isLargeSplit: true,
                    showTranslation: showTranslation,
                    showRomaji: showRomaji,
                    onToggleTranslation: { showTranslation.toggle() },
                    onToggleRomaji: { showRomaji.toggle() },
                    onCloseToCover: nil,
                    onSeek: { player.seek(to: $0) }
                )
                .padding(.trailing, 24)
            }
            .padding(.bottom, 10)
        }
    }

    // MARK: - 3. iPhone & iPad Portrait Stage (Coda Morphing Artwork <-> Full-Height Lyrics / Queue)

    private func codaPhonePortraitStage(track: MusicTrack, size: CGSize) -> some View {
        let isShort = size.height < 640
        let horizontalInset: CGFloat = size.width >= 560 ? 32 : 24
        let contentW = min(size.width - horizontalInset * 2, size.width >= 560 ? 460 : 420)
        // Adapt cover size & vertical rhythm for both standard phones, short folded screens (iPhone Duo 466×678),
        // and medium portrait screens (iPhone Duo unfolded 669×951).
        let coverSide = max(isShort ? 168 : 220, min(contentW, size.height - (isShort ? 344 : 405)))

        return VStack(spacing: 0) {
            // Centered Top Grabber Handle
            Button { closePlayer() } label: {
                Capsule()
                    .fill(Color.white.opacity(0.48))
                    .frame(width: 48, height: 5)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)

            if portraitPanel != .artwork {
                // Coda compact 60x60 top track header when Lyrics or Queue is open
                HStack(spacing: 12) {
                    Button {
                        withAnimation(DS.motion(.easeInOut(duration: 0.24), reduce: reduceMotion)) {
                            portraitPanel = .artwork
                        }
                    } label: {
                        YMCoverImage(url: track.coverURL, corner: 10)
                            .frame(width: 60, height: 60)
                            .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
                            .musicContinuityMatch("music.cover", in: playerNS)
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    Button { store.toggleFavorite(track) } label: {
                        let fav = store.isFavorite(track)
                        Image(systemName: fav ? "heart.fill" : "heart")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(fav ? CodaTheme.heart : .white.opacity(0.82))
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)

                    codaMoreMenu(for: track)
                }
                .padding(.horizontal, horizontalInset)
                .padding(.top, 4)
                .padding(.bottom, 8)
                .transition(.opacity)
            }

            // Center Stage: Generous Edge-Balanced Artwork OR Full-Height Lyrics / Queue
            Group {
                switch portraitPanel {
                case .artwork:
                    VStack {
                        Spacer(minLength: isShort ? 4 : 10)
                        YMCoverImage(url: track.coverURL, corner: isShort ? 20 : 24)
                            .frame(width: coverSide, height: coverSide)
                            .codaConcentricClip(fallback: isShort ? 20 : 24)
                            .codaConcentricBorder(Color.white.opacity(0.14), lineWidth: 0.6, fallback: isShort ? 20 : 24)
                            .shadow(
                                color: .black.opacity(player.isPlaying ? 0.46 : 0.24),
                                radius: player.isPlaying ? 30 : 14,
                                y: player.isPlaying ? 18 : 8
                            )
                            .scaleEffect(player.isPlaying ? 1.0 : 0.86)
                            .animation(DS.motion(.spring(response: 0.42, dampingFraction: 0.72), reduce: reduceMotion), value: player.isPlaying)
                            .musicContinuityMatch("music.cover", in: playerNS)
                            .onTapGesture {
                                withAnimation(DS.motion(.easeInOut(duration: 0.24), reduce: reduceMotion)) {
                                    portraitPanel = .lyrics
                                }
                            }
                        Spacer(minLength: isShort ? 6 : 16)
                    }
                case .lyrics:
                    NowPlayingLyricsHost(
                        lyricState: player.lyricState,
                        trackId: track.id,
                        trackTitle: track.title,
                        trackArtist: track.artist,
                        lyrics: player.lyrics,
                        isVisible: true,
                        isLargeSplit: false,
                        showTranslation: showTranslation,
                        showRomaji: showRomaji,
                        onToggleTranslation: { showTranslation.toggle() },
                        onToggleRomaji: { showRomaji.toggle() },
                        onCloseToCover: {
                            withAnimation(DS.motion(.easeInOut(duration: 0.24), reduce: reduceMotion)) {
                                portraitPanel = .artwork
                            }
                        },
                        onSeek: { player.seek(to: $0) }
                    )
                case .queue:
                    codaInlineQueuePanel
                        .padding(.horizontal, 12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom Control Cluster (1:1 Coda vertical rhythm, pinned cleanly to bottom safe area)
            VStack(spacing: 0) {
                if portraitPanel == .artwork {
                    VStack(alignment: .leading, spacing: 5) {
                        codaTrackInfoRow(track: track, titleSize: 22, artistSize: 15.5)
                        if let msg = player.statusMessage {
                            Text(msg)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                        }
                    }
                    .padding(.bottom, isShort ? 10 : 18)
                }

                // Scrubber + Centered Lossless/Hi-Res Quality Capsule
                codaScrubberWithQuality(track: track)
                    .padding(.bottom, isShort ? 12 : 22)

                // Unboxed Clean Coda 5-Button Transport Controls
                codaTransportRow(playSize: isShort ? 36 : 40, skipSize: isShort ? 24 : 28, auxSize: 17)
                    .padding(.bottom, isShort ? 12 : 22)

                // System Volume Bar (Coda / Apple Music signature)
                CodaSystemVolumeBar()
                    .padding(.bottom, isShort ? 8 : 14)

                // Bottom Utility Bar (strictly fixed 44pt height so AVRoutePickerView can NEVER expand vertically!)
                HStack(spacing: 0) {
                    ZStack {
                        Image(systemName: audioRoute.symbolName)
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(0.76))
                        MusicRoutePickerButton(tint: .clear)
                            .frame(width: 40, height: 40)
                            .opacity(0.02)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)

                    codaPortraitUtilityBtn(icon: "quote.bubble", active: portraitPanel == .lyrics) {
                        withAnimation(DS.motion(.easeInOut(duration: 0.24), reduce: reduceMotion)) {
                            portraitPanel = portraitPanel == .lyrics ? .artwork : .lyrics
                        }
                    }
                    codaPortraitUtilityBtn(icon: "slider.vertical.3", active: fxStore.settings.on) {
                        showEffectsSheet = true
                    }
                    codaPortraitUtilityBtn(icon: "dot.radiowaves.left.and.right", active: false) {
                        openAlternatives(for: track)
                    }
                    codaPortraitUtilityBtn(icon: "list.bullet", active: portraitPanel == .queue) {
                        withAnimation(DS.motion(.easeInOut(duration: 0.24), reduce: reduceMotion)) {
                            portraitPanel = portraitPanel == .queue ? .artwork : .queue
                        }
                    }
                }
                .frame(height: 44)
            }
            .frame(width: contentW)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Shared Coda Player Controls

    private func codaTrackInfoRow(track: MusicTrack, titleSize: CGFloat, artistSize: CGFloat) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.system(size: titleSize, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .musicContinuityMatch("music.title", in: playerNS, properties: .position)

                HStack(spacing: 5) {
                    Button { openArtist(for: track) } label: {
                        Text(track.artist)
                            .font(.system(size: artistSize, weight: .medium))
                            .foregroundStyle(.white.opacity(0.66))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)

                    if !track.album.isEmpty {
                        Text("·").foregroundStyle(.white.opacity(0.36))
                        Button { openAlbum(for: track) } label: {
                            Text(track.album)
                                .font(.system(size: artistSize - 1))
                                .foregroundStyle(.white.opacity(0.54))
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Spacer(minLength: 4)

            Button { store.toggleFavorite(track) } label: {
                let fav = store.isFavorite(track)
                Image(systemName: fav ? "heart.fill" : "heart")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(fav ? CodaTheme.heart : .white.opacity(0.84))
                    .frame(width: 38, height: 38)
            }
            .buttonStyle(PressScale(scale: 0.90))

            codaMoreMenu(for: track)
        }
    }

    private func codaMoreMenu(for track: MusicTrack) -> some View {
        Menu {
            Button { showSignalSheet = true } label: {
                Label("音质与信号链路", systemImage: "waveform")
            }
            Button { openAlternatives(for: track) } label: {
                Label("音源优选与换源", systemImage: "arrow.triangle.2.circlepath")
            }
            Button { showEffectsSheet = true } label: {
                Label("均衡器与音效", systemImage: "slider.vertical.3")
            }
            Button { showSleepSheet = true } label: {
                Label(
                    player.sleepRemainingSec != nil
                        ? "睡眠定时（余 \(max(1, (player.sleepRemainingSec ?? 0) / 60)) 分）"
                        : "睡眠定时",
                    systemImage: "moon.zzz"
                )
            }
            Divider()
            Button { openArtist(for: track) } label: {
                Label("查看歌手：\(track.primaryArtistName)", systemImage: "person.crop.circle")
            }
            if !track.album.isEmpty {
                Button { openAlbum(for: track) } label: {
                    Label("查看专辑：\(track.album)", systemImage: "opticaldisc")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.84))
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.white.opacity(0.14)))
        }
    }

    private func codaScrubberWithQuality(track: MusicTrack) -> some View {
        let qLabel = player.activeQualityLabel.isEmpty ? track.qualityLabel : player.activeQualityLabel
        let isLossless = player.signalPath?.isLossless == true
            || qLabel.localizedCaseInsensitiveContains("FLAC")
            || qLabel.localizedCaseInsensitiveContains("无损")
            || qLabel.localizedCaseInsensitiveContains("Hi-Res")

        return ZStack(alignment: .bottom) {
            NowPlayingScrubberView(clock: player.clock) { target in
                player.seek(to: target)
            }

            Button { showSignalSheet = true } label: {
                CodaQualityCapsule(label: qLabel, lossless: isLossless, onDark: true)
            }
            .buttonStyle(PressScale(scale: 0.94))
            .offset(y: 2)
        }
    }

    private func codaTransportRow(playSize: CGFloat, skipSize: CGFloat, auxSize: CGFloat) -> some View {
        HStack(spacing: 0) {
            // Play Mode
            Button { player.playMode = player.playMode.next } label: {
                let highlighted = player.playMode != .loopAll
                Image(systemName: player.playMode.icon)
                    .font(.system(size: auxSize, weight: .semibold))
                    .foregroundStyle(.white.opacity(highlighted ? 1.0 : 0.68))
                    .frame(width: 38, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(highlighted ? Color.white.opacity(0.15) : Color.clear)
                    )
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(PressScale(scale: 0.90))

            // Previous
            Button { player.previousTrack() } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: skipSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(PressScale(scale: 0.90))

            // Play / Pause (pure crisp Apple Music / Coda glyph)
            Button { player.togglePlayPause() } label: {
                Group {
                    if player.isLoading {
                        ProgressView().tint(.white).scaleEffect(1.1)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: playSize, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 60, height: 56)
            }
            .musicContinuityMatch("music.play", in: playerNS)
            .frame(maxWidth: .infinity)
            .buttonStyle(PressScale(scale: 0.88))

            // Next
            Button { player.nextTrack() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: skipSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(PressScale(scale: 0.90))

            // Playback Rate
            Button {
                let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
                let idx = rates.firstIndex(where: { abs($0 - player.playbackRate) < 0.05 }) ?? 1
                player.playbackRate = rates[(idx + 1) % rates.count]
            } label: {
                let active = abs(player.playbackRate - 1.0) > 0.05
                Text(String(format: "%g×", player.playbackRate))
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(active ? 1.0 : 0.68))
                    .frame(width: 38, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(active ? Color.white.opacity(0.15) : Color.clear)
                    )
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(PressScale(scale: 0.90))
        }
        .frame(height: 58)
    }

    private func codaPanelToggle(icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white.opacity(active ? 1.0 : 0.65))
                .frame(width: 38, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(active ? Color.white.opacity(0.18) : Color.clear)
                )
        }
        .buttonStyle(PressScale(scale: 0.92))
    }

    private func codaPortraitUtilityBtn(icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white.opacity(active ? 1.0 : 0.68))
                .frame(width: 40, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(active ? Color.white.opacity(0.18) : Color.clear)
                )
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(PressScale(scale: 0.92))
    }

    // MARK: - In-Place Right Panels (Queue + EQ/Sources over Fluid Backdrop)

    private var codaInlineQueuePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("待播清单")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                Text("\(player.queue.count) 首 · \(player.playMode.label)")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            if player.queue.isEmpty {
                Spacer()
                Text("当前播放队列为空")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 4) {
                        ForEach(player.queue) { t in
                            let on = player.currentTrack?.id == t.id
                            HStack(spacing: 12) {
                                Button {
                                    player.play(track: t, in: player.queue)
                                } label: {
                                    HStack(spacing: 12) {
                                        YMCoverImage(url: t.coverURL, corner: 7)
                                            .frame(width: 46, height: 46)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(t.title)
                                                .font(.system(size: 15, weight: on ? .semibold : .medium))
                                                .foregroundStyle(on ? .white : .white.opacity(0.88))
                                                .lineLimit(1)
                                            Text(t.artist)
                                                .font(.system(size: 12.5))
                                                .foregroundStyle(.white.opacity(0.55))
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if on {
                                            CodaPlayingEqualizer(active: player.isPlaying, color: .white, height: 13)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        player.removeFromQueue(trackId: t.id)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.45))
                                        .frame(width: 28, height: 28)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(on ? Color.white.opacity(0.14) : Color.clear)
                            )
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 28)
                }
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.03),
                            .init(color: .black, location: 0.92),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
    }

    private func codaInlineToolsPanel(track: MusicTrack) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                Text("音源与音效")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.top, 10)

                HStack(spacing: 10) {
                    Button { showSignalSheet = true } label: {
                        Label("音质与链路", systemImage: "waveform")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)

                    Button { showEffectsSheet = true } label: {
                        Label(fxStore.settings.on ? "均衡器 · \(fxStore.settings.preset)" : "均衡器", systemImage: "slider.vertical.3")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(fxStore.settings.on ? CodaTheme.accent.opacity(0.55) : Color.white.opacity(0.14))
                            )
                    }
                    .buttonStyle(.plain)

                    Button { showSleepSheet = true } label: {
                        Label(
                            player.sleepRemainingSec != nil ? "\(max(1, (player.sleepRemainingSec ?? 0) / 60))分" : "定时",
                            systemImage: "moon.zzz"
                        )
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 88, height: 42)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("可用音源线路")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        Spacer()
                        Button { loadAlternatives(for: track) } label: {
                            Label("重新探测", systemImage: "arrow.clockwise")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        .buttonStyle(.plain)
                    }

                    if loadingAlts {
                        HStack(spacing: 8) {
                            ProgressView().tint(.white)
                            Text("正在探测各音源线路…")
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                        .padding(.vertical, 20)
                    } else if alternatives.isEmpty {
                        Text("点右上角「重新探测」并行查找其他可用音源")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.vertical, 12)
                    } else {
                        ForEach(alternatives) { alt in
                            Button {
                                player.switchStream(to: alt)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(alt.displaySourceName) · \(alt.qualityLabel)")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.white)
                                        Text("\(alt.track.title) · \(alt.latencyMs)ms")
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white.opacity(0.58))
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if alt.resolvedURL != nil {
                                        Text(alt.entitlement == .full ? "直连" : "试听")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundStyle(alt.entitlement == .full ? Color(red: 0.04, green: 0.04, blue: 0.05) : .white)
                                            .padding(.horizontal, 10)
                                            .frame(height: 24)
                                            .background(Capsule().fill(alt.entitlement == .full ? CodaTheme.accent : Color.white.opacity(0.18)))
                                    }
                                }
                                .padding(12)
                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.10)))
                            }
                            .disabled(alt.resolvedURL == nil)
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
    }

    // MARK: - Navigation & Sheet Helpers

    private func openArtist(for track: MusicTrack) {
        closePlayer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            Router.push(.musicArtist(MusicArtistRef(
                name: track.primaryArtistName,
                artistId: track.artistId,
                source: track.source,
                coverURL: track.coverURL,
                pluginId: track.pluginId
            )))
        }
    }

    private func openAlbum(for track: MusicTrack) {
        guard !track.album.isEmpty || track.albumId != nil else { return }
        closePlayer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            Router.push(.musicAlbum(MusicAlbumRef(
                name: track.album.isEmpty ? track.title : track.album,
                albumId: track.albumId,
                artist: track.primaryArtistName,
                artistId: track.artistId,
                source: track.source,
                coverURL: track.coverURL,
                pluginId: track.pluginId
            )))
        }
    }

    private func openAlternatives(for track: MusicTrack) {
        showAlternativesSheet = true
        loadAlternatives(for: track)
    }

    private func loadAlternatives(for track: MusicTrack) {
        loadingAlts = true
        let enabled = store.enabledOnlineSources
        let nas = store.nasConfigs
        var cookies: [MusicSourceKind: String] = [:]
        for p in store.sourcePrefs { if let c = p.customCookie { cookies[p.kind] = c } }
        Task {
            alternatives = await MusicProviderHub.shared.findAlternatives(for: track, cookies: cookies, enabledSources: enabled, nasConfigs: nas)
            loadingAlts = false
        }
    }

    private var signalPathSheet: some View {
        let activeSource = player.currentTrack?.source ?? .netease
        let tiers = MusicAudioQuality.supportedQualities(for: activeSource)
        return DSSheet("音质切换与信号链路", subtitle: "\(activeSource.fullName) · \(audioRoute.shortDeviceBadge)") {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: audioRoute.symbolName)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(audioRoute.isWiredOrDAC ? CodaTheme.accent : .white.opacity(0.82))
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前输出设备：\(audioRoute.portName)")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(.primary)
                            Text(audioRoute.capabilityNote)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        MusicRoutePickerButton(tint: .white)
                            .frame(width: 28, height: 28)
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.08)))

                    HStack {
                        Text("\(activeSource.fullName) 可选音质档位")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !player.activeQualityLabel.isEmpty {
                            Text("实播：\(player.activeQualityLabel)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(CodaTheme.accent)
                        }
                    }

                    VStack(spacing: 8) {
                        ForEach(tiers) { q in
                            let selected = store.settings.preferredQuality == q
                                || (tiers.count == 1)
                                || (q == .lossless && store.settings.preferredQuality == .hires && !tiers.contains(.hires))
                            Button {
                                player.switchQuality(to: q)
                                showSignalSheet = false
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(q.platformLabel(for: activeSource))
                                                .font(.system(size: 14.5, weight: .bold))
                                                .foregroundStyle(selected ? CodaTheme.accent : .primary)
                                            if q == .hires || q == .lossless {
                                                Text(q == .hires ? "HR" : "SQ")
                                                    .font(.system(size: 9.5, weight: .black))
                                                    .foregroundStyle(Color(red: 0.04, green: 0.04, blue: 0.05))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1.5)
                                                    .background(Capsule().fill(CodaTheme.accent))
                                            }
                                            if audioRoute.isBluetooth && (q == .hires || q == .lossless) {
                                                Text("蓝牙重采样")
                                                    .font(.system(size: 9.5, weight: .semibold))
                                                    .foregroundStyle(.orange)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1.5)
                                                    .background(Capsule().fill(Color.orange.opacity(0.16)))
                                            }
                                        }
                                        Text(q.platformDetail(for: activeSource))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if selected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 18))
                                            .foregroundStyle(CodaTheme.accent)
                                    }
                                }
                                .padding(12)
                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(selected ? 0.12 : 0.06)))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Text("当前音频信号链路")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)

                    if let sp = player.signalPath {
                        signalRow("01 音源解析", sp.sourceStage, accent: true)
                        signalRow("02 流媒体传输", sp.streamStage, accent: sp.isCached)
                        signalRow("03 本机解码", sp.decodeStage, accent: sp.isLossless)
                        Button {
                            showSignalSheet = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { showEffectsSheet = true }
                        } label: {
                            signalRow("04 音效处理", sp.processingStage, accent: fxStore.settings.on)
                        }
                        .buttonStyle(.plain)
                        signalRow("05 声学输出", sp.outputStage, accent: audioRoute.isWiredOrDAC)
                    } else {
                        Text("等待音频流初始化…").foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
            .onAppear {
                audioRoute.refresh()
                player.refreshSignalPathOutput()
            }
        }
    }

    private func signalRow(_ title: String, _ detail: String, accent: Bool) -> some View {
        HStack(spacing: 12) {
            Circle().fill(accent ? CodaTheme.accent : Color.white.opacity(0.35)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Text(detail).font(.system(size: 14.5, weight: .medium))
            }
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private var alternativesSheet: some View {
        DSSheet("音源优选与换源", subtitle: "并行检索全部已启用音源，点按立即切源") {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Button { store.settings.autoFallback.toggle() } label: {
                                Text(store.settings.autoFallback ? "自动换源：开" : "自动换源：关")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(store.settings.autoFallback ? CodaTheme.accent : .secondary)
                                    .padding(.horizontal, 12)
                                    .frame(height: 30)
                                    .background(Capsule().fill(store.settings.autoFallback ? CodaTheme.accent.opacity(0.18) : Color.white.opacity(0.08)))
                            }
                            .buttonStyle(.plain)

                            if !lxStore.sources.isEmpty {
                                Button { lxStore.preferLXSource.toggle() } label: {
                                    Text(lxStore.preferLXSource ? "优先洛雪：开" : "优先洛雪：关")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(lxStore.preferLXSource ? CodaTheme.accent : .secondary)
                                        .padding(.horizontal, 12)
                                        .frame(height: 30)
                                        .background(Capsule().fill(lxStore.preferLXSource ? CodaTheme.accent.opacity(0.18) : Color.white.opacity(0.08)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !lxStore.sources.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("快捷切换洛雪音源")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.secondary)
                            let topEnabledId = lxStore.sources.first(where: \.enabled)?.id
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(lxStore.sources) { cfg in
                                        let isTop = cfg.id == topEnabledId
                                        Button {
                                            player.switchLxSourceAndResolve(cfg)
                                            showAlternativesSheet = false
                                        } label: {
                                            Text(isTop ? "★ \(cfg.name)" : (cfg.enabled ? cfg.name : "\(cfg.name)（停用）"))
                                                .font(.system(size: 12.5, weight: isTop ? .bold : .medium))
                                                .foregroundStyle(isTop ? CodaTheme.accent : (cfg.enabled ? .primary : .secondary))
                                                .padding(.horizontal, 12)
                                                .frame(height: 32)
                                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(isTop ? CodaTheme.accent.opacity(0.20) : Color.white.opacity(cfg.enabled ? 0.1 : 0.04)))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }

                    Text("本曲可用直连线路")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.secondary)

                    if loadingAlts {
                        HStack(spacing: 10) {
                            ProgressView().tint(CodaTheme.accent)
                            Text("正在并行检索全部已启用音源…")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    } else if alternatives.isEmpty {
                        Text("未在其他已启用音源找到可播版本")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    } else {
                        ForEach(alternatives) { alt in
                            Button {
                                player.switchStream(to: alt)
                                showAlternativesSheet = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(alt.displaySourceName) · \(alt.qualityLabel)")
                                            .font(.system(size: 14.5, weight: .semibold))
                                        Text("\(alt.track.title) — \(alt.track.artist) · \(alt.latencyMs)ms")
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if alt.resolvedURL != nil {
                                        Text(alt.entitlement == .full ? "直连" : "试听")
                                            .font(.system(size: 11.5, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 10)
                                            .frame(height: 24)
                                            .background(Capsule().fill(alt.entitlement == .full ? CodaTheme.accent : Color.white.opacity(0.18)))
                                    } else {
                                        Text("不可播").font(.system(size: 11.5)).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(12)
                                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.06)))
                            }
                            .disabled(alt.resolvedURL == nil)
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(18)
            }
        }
    }

    private var queueSheet: some View {
        DSSheet("播放队列", subtitle: "共 \(player.queue.count) 首 · \(player.playMode.label)") {
            List {
                ForEach(player.queue) { t in
                    MusicTrackRow(track: t, isCurrent: player.currentTrack?.id == t.id) {
                        player.play(track: t, in: player.queue)
                        showQueueSheet = false
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 18, bottom: 2, trailing: 18))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            DS.tick()
                            withAnimation(DS.motion(DS.select, reduce: reduceMotion)) {
                                player.removeFromQueue(trackId: t.id)
                            }
                            if player.queue.isEmpty { showQueueSheet = false }
                        } label: {
                            Label("移除", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    private var sleepTimerSheet: some View {
        DSSheet("睡眠定时", subtitle: "到期前 30 秒平滑淡出，后台安全停止并释放音频会话") {
            VStack(spacing: 10) {
                ForEach([0, 15, 30, 45, 60], id: \.self) { mins in
                    Button {
                        player.setSleepTimer(minutes: mins == 0 ? nil : mins)
                        showSleepSheet = false
                    } label: {
                        HStack {
                            Text(mins == 0 ? "关闭定时" : "\(mins) 分钟后停止")
                                .font(.system(size: 15, weight: .medium))
                            Spacer()
                            if mins > 0, let rem = player.sleepRemainingSec, abs(rem / 60 - mins) <= 1 {
                                Circle().fill(CodaTheme.accent).frame(width: 8, height: 8)
                            }
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(18)
        }
    }
}

// MARK: - Overlay Clip Shape (Unchanged Continuity Behavior)

private struct MusicOverlayClipShape: Shape {
    var radius: CGFloat
    var insets: EdgeInsets

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        if radius > 0.5 {
            let full = CGRect(
                x: rect.minX - insets.leading,
                y: rect.minY - insets.top,
                width: rect.width + insets.leading + insets.trailing,
                height: rect.height + insets.top + insets.bottom
            )
            return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: full)
        }
        return Path(rect.insetBy(dx: -10000, dy: -10000))
    }
}

// MARK: - Coda Thin Capsule Scrubber (Isolated Clock Observer)

private struct NowPlayingScrubberView: View {
    @ObservedObject var clock: MusicPlaybackClock
    let onSeek: (Double) -> Void
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0

    var body: some View {
        let dur = max(1, clock.duration)
        let shown = scrubbing ? scrubValue : clock.currentTime
        let frac = min(max(shown / dur, 0), 1)

        VStack(spacing: 7) {
            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let railH: CGFloat = scrubbing ? 9 : 6
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.25))
                    Capsule().fill(Color.white)
                        .frame(width: w * frac)
                }
                .frame(height: railH)
                .frame(maxHeight: .infinity)
                .animation(.easeOut(duration: 0.14), value: scrubbing)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            scrubbing = true
                            let ratio = min(max(v.location.x / w, 0), 1)
                            scrubValue = ratio * dur
                        }
                        .onEnded { v in
                            let ratio = min(max(v.location.x / w, 0), 1)
                            onSeek(ratio * dur)
                            scrubbing = false
                        }
                )
            }
            .frame(height: 18)

            HStack {
                Text(fmtTime(shown))
                Spacer()
                Text("-\(fmtTime(max(0, dur - shown)))")
            }
            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
        }
    }

    private func fmtTime(_ s: Double) -> String {
        let i = max(0, Int(s.rounded()))
        return String(format: "%d:%02d", i / 60, i % 60)
    }
}

// MARK: - Coda / Apple Music Style Lyrics Stage (Progressive Blur + Opacity Falloff + Glow)

/// Observes `MusicLyricState` locally so lyric line advances only diff `NowPlayingLyricsStage`
/// instead of invalidating `MusicNowPlayingView` or `RootTabView`.
private struct NowPlayingLyricsHost: View {
    @ObservedObject var lyricState: MusicLyricState
    let trackId: String
    let trackTitle: String
    let trackArtist: String
    let lyrics: [MusicLyricLine]
    let isVisible: Bool
    var isLargeSplit: Bool = false
    let showTranslation: Bool
    let showRomaji: Bool
    let onToggleTranslation: () -> Void
    let onToggleRomaji: () -> Void
    let onCloseToCover: (() -> Void)?
    let onSeek: (Double) -> Void

    var body: some View {
        NowPlayingLyricsStage(
            trackId: trackId,
            trackTitle: trackTitle,
            trackArtist: trackArtist,
            lyrics: lyrics,
            activeIndex: lyricState.activeIndex,
            isVisible: isVisible,
            isLargeSplit: isLargeSplit,
            showTranslation: showTranslation,
            showRomaji: showRomaji,
            onToggleTranslation: onToggleTranslation,
            onToggleRomaji: onToggleRomaji,
            onCloseToCover: onCloseToCover,
            onSeek: onSeek
        )
        .equatable()
    }
}

private struct NowPlayingLyricsStage: View, Equatable {
    let trackId: String
    let trackTitle: String
    let trackArtist: String
    let lyrics: [MusicLyricLine]
    let activeIndex: Int
    let isVisible: Bool
    var isLargeSplit: Bool = false
    let showTranslation: Bool
    let showRomaji: Bool
    let onToggleTranslation: () -> Void
    let onToggleRomaji: () -> Void
    let onCloseToCover: (() -> Void)?
    let onSeek: (Double) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.trackId == rhs.trackId
            && lhs.activeIndex == rhs.activeIndex
            && lhs.isVisible == rhs.isVisible
            && lhs.isLargeSplit == rhs.isLargeSplit
            && lhs.showTranslation == rhs.showTranslation
            && lhs.showRomaji == rhs.showRomaji
            && lhs.lyrics.count == rhs.lyrics.count
            && lhs.lyrics.first?.text == rhs.lyrics.first?.text
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func jumpToActive(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !lyrics.isEmpty else { return }
        let target = min(max(0, activeIndex), lyrics.count - 1)
        let targetId = lyrics[target].id
        if animated && !reduceMotion {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                proxy.scrollTo(targetId, anchor: UnitPoint(x: 0.5, y: 0.36))
            }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                proxy.scrollTo(targetId, anchor: UnitPoint(x: 0.5, y: 0.36))
            }
        }
    }

    var body: some View {
        let primarySize: CGFloat = isLargeSplit ? 28 : 23
        let inactiveSize: CGFloat = isLargeSplit ? 24 : 20

        VStack(spacing: 0) {
            if lyrics.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Text("暂无同步歌词")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.68))
                    Text("\(trackTitle) — \(trackArtist)")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.white.opacity(0.45))
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { onCloseToCover?() }
            } else {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: isLargeSplit ? 24 : 20) {
                            ForEach(lyrics) { line in
                                let signedDist = line.id - activeIndex
                                let absDist = abs(signedDist)
                                let isCurrent = absDist == 0
                                let alpha: Double = {
                                    if isCurrent { return 1.0 }
                                    if signedDist < 0 { return 0.30 }
                                    return max(0.30, 0.58 - Double(absDist) * 0.055)
                                }()

                                Button { onSeek(line.timeSec) } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        if showRomaji, let ro = line.romaji, !ro.isEmpty {
                                            Text(ro)
                                                .font(.system(size: isLargeSplit ? 14 : 12.5, weight: .semibold))
                                                .foregroundStyle(.white.opacity(isCurrent ? 0.72 : alpha * 0.7))
                                        }
                                        Text(line.text)
                                            .font(.system(size: isCurrent ? primarySize : inactiveSize, weight: .bold))
                                            .foregroundStyle(.white.opacity(alpha))
                                        if showTranslation, let tr = line.translation, !tr.isEmpty {
                                            Text(tr)
                                                .font(.system(size: isLargeSplit ? 17 : 15, weight: .semibold))
                                                .foregroundStyle(.white.opacity(isCurrent ? 0.76 : alpha * 0.78))
                                        }
                                    }
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .scaleEffect(isCurrent ? 1.0 : 0.97, anchor: .leading)
                                    .animation(.spring(response: 0.38, dampingFraction: 0.84), value: activeIndex)
                                }
                                .buttonStyle(.plain)
                                .id(line.id)
                            }
                        }
                        .padding(.horizontal, isLargeSplit ? 16 : 26)
                        .padding(.vertical, 140)
                    }
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .black, location: 0.10),
                                .init(color: .black, location: 0.86),
                                .init(color: .clear, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .onAppear {
                        if isVisible {
                            jumpToActive(proxy, animated: false)
                            DispatchQueue.main.async { jumpToActive(proxy, animated: false) }
                        }
                    }
                    .compatOnChange(of: isVisible) { nowVisible in
                        if nowVisible {
                            jumpToActive(proxy, animated: false)
                            DispatchQueue.main.async { jumpToActive(proxy, animated: false) }
                        }
                    }
                    .compatOnChange(of: trackId) { _ in
                        if isVisible {
                            jumpToActive(proxy, animated: false)
                            DispatchQueue.main.async { jumpToActive(proxy, animated: false) }
                        }
                    }
                    .compatOnChange(of: lyrics.count) { _ in
                        if isVisible { jumpToActive(proxy, animated: false) }
                    }
                    .compatOnChange(of: activeIndex) { _ in
                        if isVisible { jumpToActive(proxy, animated: true) }
                    }
                }
            }

            // Bottom subtle annotation bar (Coda Lyrics footer: Romaji + Translation)
            HStack(spacing: 8) {
                if let onCloseToCover {
                    Button(action: onCloseToCover) {
                        HStack(spacing: 4) {
                            Image(systemName: "photo").font(.system(size: 11, weight: .semibold))
                            Text("封面").font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Button(action: onToggleRomaji) {
                    Text("音")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(showRomaji ? 1.0 : 0.62))
                        .frame(width: 32, height: 28)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(showRomaji ? Color.white.opacity(0.22) : Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                Button(action: onToggleTranslation) {
                    Text("译")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(showTranslation ? 1.0 : 0.62))
                        .frame(width: 32, height: 28)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(showTranslation ? Color.white.opacity(0.22) : Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, isLargeSplit ? 16 : 26)
            .padding(.vertical, 6)
        }
    }
}
