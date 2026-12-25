import SwiftUI
import UIKit
import AVFoundation

struct EpisodeRange: Hashable {
    let start: Int
    let end: Int
    init(_ start: Int, _ end: Int) { self.start = start; self.end = end }
}

enum EpisodeGroups {
    /// Group size: 30 (≤300 eps), 50 (≤600), 60 (more). Tablet portrait uses 50 per tab so 8–10 col grids fill naturally.
    static func size(for total: Int, groupLimit: Int = 30) -> Int {
        if total <= groupLimit { return max(total, 1) }
        if total <= 300 { return groupLimit }
        if total <= 600 { return max(groupLimit, 50) }
        return 60
    }
    static func ranges(total: Int, groupLimit: Int = 30) -> [EpisodeRange] {
        guard total > 0 else { return [] }
        let g = size(for: total, groupLimit: groupLimit)
        if total <= g { return [EpisodeRange(0, total - 1)] }
        var out: [EpisodeRange] = []
        var i = 0
        while i < total {
            out.append(EpisodeRange(i, min(i + g - 1, total - 1)))
            i += g
        }
        return out
    }
    static func label(_ r: EpisodeRange, episodes: [HGEpisode]) -> String {
        let a = episodes.indices.contains(r.start) ? episodes[r.start].ep : r.start + 1
        let b = episodes.indices.contains(r.end) ? episodes[r.end].ep : r.end + 1
        return a == b ? "\(a)" : "\(a)-\(b)"
    }
    /// Sources that name their episodes ("20240105期", "正片", "番外") need the names; plain "第 12 集" lists read better as numbers.
    static func named(_ episodes: [HGEpisode]) -> Bool {
        episodes.contains { e in
            let t = e.title.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return false }
            let core = t.replacingOccurrences(of: "第", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " 集话期回EePp."))
            return Int(core) != e.ep
        }
    }
    /// Smart 2-row inline preview range anchored around the user's resume episode so both the active episode and
    /// upcoming episodes are immediately tappable without flooding the page.
    static func previewRange(total: Int, columns: Int, rows: Int = 2, resume: Int?, ascending: Bool) -> EpisodeRange {
        guard total > 0 else { return EpisodeRange(0, -1) }
        let cols = max(1, columns)
        let limit = cols * max(1, rows)
        guard total > limit else { return EpisodeRange(0, total - 1) }
        if let r = resume, r >= 0, r < total {
            let rowAlignedStart = (r / cols) * cols
            let start = min(max(0, rowAlignedStart), total - limit)
            return EpisodeRange(start, start + limit - 1)
        }
        if ascending {
            return EpisodeRange(0, limit - 1)
        } else {
            return EpisodeRange(total - limit, total - 1)
        }
    }
}

struct DramaDetailView: View {
    private let initialSeries: HGSeries
    let seededDetail: HGSeriesDetail?
    @State private var activeSeriesOverride: HGSeries? = nil
    private var series: HGSeries { activeSeriesOverride ?? initialSeries }

    init(series: HGSeries, seededDetail: HGSeriesDetail? = nil) {
        self.initialSeries = series
        self.seededDetail = seededDetail
    }

    @State private var detail: HGSeriesDetail?
    @State private var error: Error?
    @State private var group = 0
    @State private var ascending = true
    /// Selected 线路 (`HGPlayLine.id`).
    @State private var lineID: String?
    /// Episode cells show names instead of numbers (computed once per line).
    @State private var namedEpisodes = false
    @State private var seasons: [HGSeries] = []
    /// Long-video sites: resolved 播放源 list (preloaded so the player starts instantly).
    @State private var sources: [HGStream] = []
    @State private var sourcesError: String?
    @State private var sourcesVerify: VerifyTarget?
    @State private var verifySheet: VerifyTarget?
    /// Half-screen drawer for all episodes + deferred NavigationStack push on pick.
    @State private var showAllEpisodes = false
    @State private var showSwitchSource = false
    @State private var pendingSheetPlayIndex: Int?
    @State private var sheetPlayIndex: Int = 0
    @State private var pushSheetPlay = false
    @State private var activeBlockVideo: HGDetailBlock? = nil
    @State private var lightboxImageURL: String? = nil
    @State private var nestedLoadingMore = false
    @State private var nestedLoadError: String? = nil
    @Environment(\.zoomNS) private var ns

    @State private var detailPinned = false
    @State private var titleCollapse: CGFloat = 0
    @State private var actionsOut = false
    @State private var barCompact = false
    @State private var scrollTrack = ScrollTrack()
    @State private var introOpen = false
    @State private var introClamped = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutMetrics) private var layout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appVisualTheme) private var visualTheme

    /// Scroll bookkeeping that must not invalidate the page.
    private final class ScrollTrack { var turn: CGFloat = 0 }

    private var pinned: Bool { detailPinned }
    private var title: String { detail?.title ?? series.title }

    private var useTwoPane: Bool { layout.tier == .expanded && layout.isLandscape && detail != nil }
    private var usePortraitEditorial: Bool { !useTwoPane && !layout.isLandscape && layout.tier != .compact && detail != nil }
    private var isTabletLayout: Bool { useTwoPane || usePortraitEditorial }
    private var epGroupLimit: Int { usePortraitEditorial ? 50 : 30 }
    private var episodeCols: Int { namedEpisodes ? max(2, layout.episodeCols / 2) : layout.episodeCols }

    /// Episodes of the selected line (the default line when there is only one).
    private func episodes(_ d: HGSeriesDetail) -> [HGEpisode] {
        guard let id = lineID, let line = d.lines.first(where: { $0.id == id }) else { return d.episodes }
        return line.episodes
    }
    /// Single long videos pick a 播放源; anything with several episodes (短剧, TVBox, 采集站) picks an episode.
    private func showsEpisodes(_ d: HGSeriesDetail) -> Bool { !series.source.isLongVideo || episodes(d).count > 1 }

    var body: some View {
        Group {
            if useTwoPane, let d = detail {
                twoPane(d)
            } else if usePortraitEditorial, let d = detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        portraitEditorialHero(d)
                        detailBody(d, showActions: false)
                    }
                    .padding(.top, 60)
                    .padding(.bottom, 64)
                    .compatScrollContent()
                }
                .compatOnScrolled(threshold: 220) { if detailPinned != $0 { detailPinned = $0 } }
                .scrollIndicators(.hidden)
            } else {
                phone
            }
        }
        .accessibilityIdentifier("screen.detail")
        .ignoresSafeArea(edges: .top)
        .background(STVTheme.bg.ignoresSafeArea())
        .overlay(alignment: .top) { navBar }
        .overlay(alignment: .bottom) { if !isTabletLayout { playBar } }
        .toolbar(.hidden, for: .navigationBar)
        .continuityZoomDestination(series.id, in: ns)
        .navigationDestination(isPresented: $pushSheetPlay) {
            VerticalPlayerView(series: series, startIndex: sheetPlayIndex,
                               existingCoordinator: PlaybackCoordinator.retainedForPiP.flatMap {
                                   $0.series.seriesId == series.seriesId ? $0 : nil
                               })
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("stv.pipRestoreRequested"))) { note in
            guard let co = note.object as? PlaybackCoordinator,
                  co.series.seriesId == series.seriesId else { return }
            sheetPlayIndex = co.current ?? 0
            pushSheetPlay = true
        }
        .navigationDestination(isPresented: Binding(
            get: { activeBlockVideo != nil },
            set: { if !$0 { activeBlockVideo = nil } }
        )) {
            if let blk = activeBlockVideo,
               case .video(let videoURL, let format, let poster, let headers, let caption) = blk.kind,
               let parsedURL = URL(string: videoURL) {
                let clipTitle = caption?.isEmpty == false ? caption! : title
                let isHLS = format.lowercased() == "hls" || videoURL.lowercased().contains(".m3u8")
                let prefersDirect = series.source.pluginID.flatMap { PluginStore.snapshot($0)?.manifest.prefersDirect } ?? false
                let clipSeries = HGSeries(
                    source: series.source,
                    seriesId: "\(series.seriesId)#\(blk.id)",
                    title: clipTitle,
                    cover: poster ?? cover,
                    orientation: "landscape"
                )
                let clipDetail = HGSeriesDetail(
                    source: series.source,
                    seriesId: clipSeries.seriesId,
                    title: clipTitle,
                    cover: poster ?? cover,
                    desc: "",
                    author: detail?.author,
                    actors: [],
                    onlineTime: 0,
                    totalEps: 1,
                    episodes: [HGEpisode(ep: 1, vid: blk.id, duration: 0, title: clipTitle, page: nil)]
                )
                PlayerScreen(
                    series: clipSeries,
                    startIndex: 0,
                    detail: clipDetail,
                    resolve: { _ in
                        if isHLS,
                           let proxied = LocalHLSProxy.shared.playlistURL(videoURL, headers: headers, strip: false, budget: 0, direct: prefersDirect),
                           let pu = URL(string: proxied) {
                            return .direct(pu)
                        }
                        if prefersDirect,
                           let proxied = LocalHLSProxy.shared.mp4URL(videoURL, headers: headers, budget: 0, direct: true),
                           let pu = URL(string: proxied) {
                            return .direct(pu)
                        }
                        return .remote(parsedURL, headers)
                    }
                )
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { lightboxImageURL != nil },
            set: { if !$0 { lightboxImageURL = nil } }
        )) {
            if let imgURL = lightboxImageURL {
                let gallery = (detail?.blocks ?? []).compactMap { blk -> String? in
                    if case .image(let u, _) = blk.kind { return u }
                    return nil
                }
                RichBlockLightboxView(images: gallery.isEmpty ? [imgURL] : gallery, initialURL: imgURL) {
                    lightboxImageURL = nil
                }
            }
        }
        .sheet(isPresented: $showAllEpisodes, onDismiss: {
            if let idx = pendingSheetPlayIndex {
                pendingSheetPlayIndex = nil
                sheetPlayIndex = idx
                pushSheetPlay = true
            }
        }) {
            if let d = detail {
                allEpisodesSheet(d)
            }
        }
        .sheet(isPresented: $showSwitchSource) {
            DetailSourceSwitchSheet(
                currentSeries: series,
                currentTitle: title,
                currentEpisodeCount: detail.map { max($0.totalEps, $0.episodes.count) } ?? series.episodeCount,
                onSelect: { target in
                    switchToSourceSeries(target)
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .task {
            if let seededDetail { detail = seededDetail; settle() }
            else if detail == nil { await load() }
        }
        .compatOnChange(of: detail?.episodes.count) { settle() }
        .task(id: detail?.seriesId) {
            guard let d = detail else { return }
            if series.source.isLongVideo, d.episodes.count <= 1 {
                await loadSources(d)
            }
            seasons = await SeasonStore.seasons(for: d, series: series)
        }
    }

    private var phone: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                if let d = detail { detailBody(d) }
                else if let error { ErrorStateView(error: error) { Task { await load() } }.padding(.top, 24) }
                else {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            ShimmerBlock(corner: 25).frame(height: 50)
                            ShimmerBlock(corner: 25).frame(width: 50, height: 50)
                        }
                        ForEach(0..<3, id: \.self) { i in
                            ShimmerBlock(corner: 6).frame(height: 14).frame(maxWidth: i == 2 ? 190 : .infinity)
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                            ForEach(0..<12, id: \.self) { _ in ShimmerBlock(corner: 12).frame(height: 44) }
                        }
                        .padding(.top, 8)
                    }
                    .padding(.horizontal, 20).padding(.top, 18)
                }
            }
            .frame(maxWidth: layout.detailMaxWidth)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 110)
            .compatScrollContent()
        }
        .coordinateSpace(name: "detail")
        .compatOnScrolled(threshold: series.isLandscapeCover ? 200 : 230) { if detailPinned != $0 { detailPinned = $0 } }
        .compatOnScrollBand(start: series.isLandscapeCover ? 140 : 165, span: 75, steps: 20) { progress in
            if abs(progress - titleCollapse) > 0.015 || (progress == 0 && titleCollapse != 0) || (progress == 1 && titleCollapse != 1) {
                titleCollapse = progress
            }
        }
        .compatOnScrollStep(18) { y in
            if y > scrollTrack.turn + 36 { scrollTrack.turn = y; if !barCompact { barCompact = true } }
            else if y < scrollTrack.turn - 36 { scrollTrack.turn = y; if barCompact { barCompact = false } }
        }
        .scrollIndicators(.hidden)
        .compatDefaultScrollAnchor(DebugScroll.anchor)
    }

    private func twoPane(_ d: HGSeriesDetail) -> some View {
        ZStack {
            // Ambient Glass Stage: soft optical poster halo washing seamlessly into the page ground.
            CoverBackdrop(url: cover, fallback: series.cover)
                .opacity(0.24)
                .overlay(
                    LinearGradient(
                        stops: [
                            .init(color: STVTheme.bg.opacity(0.32), location: 0),
                            .init(color: STVTheme.bg.opacity(0.84), location: 0.58),
                            .init(color: STVTheme.bg, location: 1),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)

            GeometryReader { geo in
                let maxW = min(geo.size.width, layout.detailMaxWidth ?? 1240)
                let leftW = min(max(maxW * 0.36, 330), 420)
                HStack(alignment: .top, spacing: 34) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            CoverView(url: cover, corner: 20, maxPixelSize: CoverPixels.hero, fallback: series.cover, a11yID: "detail.poster")
                                .aspectRatio(series.isLandscapeCover ? 16 / 9 : 3 / 4, contentMode: .fit)
                                .frame(maxHeight: 430)
                                .modifier(PosterLift(corner: 20))
                            DetailSourceBadge(text: series.source.label, switchable: canSwitchSource) { showSwitchSource = true }
                            Text(title).dsFont(26, .heavy, relativeTo: .title).foregroundStyle(STVTheme.text)
                            if !heroMeta.isEmpty { Text(heroMeta).dsFont(13.5, relativeTo: .footnote).foregroundStyle(STVTheme.secondary) }
                            DetailInlineStats(detail: d)
                            HStack(spacing: 10) {
                                if d.blocks.isEmpty && d.nestedItems.isEmpty {
                                    if d.isUpcoming {
                                        DetailReserveButton(series: series, detail: d, height: 48)
                                    } else {
                                        DetailPlayButton(series: series, multi: episodes(d).count > 1, height: 48, id: "detail.play", enabled: !d.episodes.isEmpty)
                                    }
                                }
                                DetailHeart(series: series, size: 48, id: "detail.favorite")
                                if canSwitchSource {
                                    DetailSwitchSourceButton(size: 48, id: "detail.switchSource") { showSwitchSource = true }
                                }
                            }
                            .padding(.top, 4)
                        }
                        .padding(.bottom, 36)
                    }
                    .scrollIndicators(.hidden)
                    .frame(width: leftW)

                    ScrollView { detailBody(d, showActions: false).padding(.bottom, 52) }
                        .scrollIndicators(.hidden)
                        .frame(maxWidth: .infinity)
                }
                .padding(.top, 70)
                .padding(.horizontal, layout.pagePadding)
                .frame(maxWidth: layout.detailMaxWidth ?? 1240)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Nav + Sticky Play Bar

    private var navBar: some View {
        let navTitleProgress = isTabletLayout ? (pinned ? 1.0 : 0.0) : max(Double(titleCollapse), pinned ? 1.0 : 0.0)
        return ZStack {
            Text(title).dsFont(17, .semibold, relativeTo: .headline).foregroundStyle(STVTheme.text).lineLimit(1)
                .padding(.horizontal, 64)
                .opacity(navTitleProgress)
                .offset(y: reduceMotion ? 0 : (1 - CGFloat(navTitleProgress)) * 8)
                .accessibilityHidden(navTitleProgress < 0.5)
            HStack(spacing: 0) {
                DSBackButton(tone: overArt ? .overlay : .glass) { dismiss() }
                Spacer(minLength: 0)
                ShareLink(item: shareText) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(overArt ? .white : STVTheme.text)
                        .frame(width: 40, height: 40)
                        .ymControlSurface(Circle(), onMedia: overArt, floating: true)
                        .contentShape(Circle().inset(by: -2))
                }
                .buttonStyle(GlassPress())
                .accessibilityLabel("分享")
                .accessibilityIdentifier("detail.share")
            }
        }
        .frame(height: 44)
        .padding(.horizontal, 16).padding(.top, 2).padding(.bottom, 8)
        .background { LiquidEdgeFade(visible: pinned || titleCollapse > 0.65) }
        .animation(DS.motion(.easeOut(duration: 0.2), reduce: reduceMotion), value: pinned)
    }

    /// Bars sit over dark imagery (Dark Mode, or 16:9 widescreen hero). In Light Mode portrait detail pages,
    /// the top artwork dissolves into bright cream behind dark status-bar text, so light frosted buttons blend cleanly.
    private var overArt: Bool { !pinned && !isTabletLayout && (colorScheme == .dark || series.isLandscapeCover) }

    private var shareText: String {
        let page = series.page.flatMap { $0.hasPrefix("http") ? "\n" + $0 : nil } ?? ""
        return "《\(title)》 · \(series.source.label)\(page)"
    }

    /// Sticky actions: play capsule + coral heart once the inline action row scrolls off-screen.
    private var playBar: some View {
        ZStack(alignment: .bottom) {
            if let d = detail, d.blocks.isEmpty, d.nestedItems.isEmpty, !d.episodes.isEmpty, actionsOut {
                HStack(spacing: 10) {
                    DetailPlayButton(series: series, multi: episodes(d).count > 1, height: 50, expand: !barCompact, floating: true, id: "detail.playbar")
                    DetailHeart(series: series, size: 50, floating: true, id: "detail.bar.favorite")
                    if barCompact { Spacer(minLength: 0) }
                }
                .padding(.horizontal, 20).padding(.bottom, 4)
                .transition(DS.transition(.move(edge: .bottom).combined(with: .opacity), reduce: reduceMotion))
            }
        }
        .animation(DS.motion(DS.panel, reduce: reduceMotion), value: barCompact)
        .animation(DS.motion(DS.panel, reduce: reduceMotion), value: actionsOut)
    }

    // MARK: - Hero (Portrait Editorial vs 16:9 Widescreen Cinema)

    private var cover: String { DetailCover.pick(detail: detail?.cover ?? "", list: series.cover) }

    @ViewBuilder private var hero: some View {
        if series.isLandscapeCover {
            landscapeHero
        } else {
            portraitHero
        }
    }

    private var portraitHero: some View {
        ZStack(alignment: .bottomLeading) {
            CoverBackdrop(url: cover, fallback: series.cover)
                .frame(maxWidth: .infinity).frame(height: 312)
                .liquidBackgroundExtension()
                .modifier(StretchyTop(height: 312))
                .overlay(
                    LinearGradient(
                        stops: colorScheme == .light ? [
                            .init(color: STVTheme.bg.opacity(0.28), location: 0),
                            .init(color: STVTheme.bg.opacity(0.10), location: 0.26),
                            .init(color: STVTheme.bg.opacity(0.68), location: 0.70),
                            .init(color: STVTheme.bg.opacity(0.95), location: 0.90),
                            .init(color: STVTheme.bg, location: 1),
                        ] : [
                            .init(color: .black.opacity(0.48), location: 0),
                            .init(color: .black.opacity(0.14), location: 0.30),
                            .init(color: STVTheme.bg.opacity(0.68), location: 0.72),
                            .init(color: STVTheme.bg.opacity(0.95), location: 0.90),
                            .init(color: STVTheme.bg, location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .allowsHitTesting(false)

            HStack(alignment: .bottom, spacing: 16) {
                CoverView(url: cover, corner: 14, maxPixelSize: CoverPixels.poster, fallback: series.cover, a11yID: "detail.poster")
                    .frame(width: 112, height: 150)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.8)
                    )
                    .modifier(PosterLift(corner: 14))

                VStack(alignment: .leading, spacing: 7) {
                    DetailSourceBadge(text: series.source.label, switchable: canSwitchSource) { showSwitchSource = true }
                    Text(title)
                        .dsFont(22, .heavy, relativeTo: .title2)
                        .foregroundStyle(STVTheme.text)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .scaleEffect(reduceMotion ? 1 : (1 - 0.14 * titleCollapse), anchor: .leading)
                        .opacity(max(0, 1 - Double(titleCollapse) * 1.4))
                        .contextMenu { Button("复制剧名", systemImage: "doc.on.doc") { UIPasteboard.general.string = title } }
                    if !heroMeta.isEmpty {
                        Text(heroMeta)
                            .dsFont(13, relativeTo: .footnote)
                            .foregroundStyle(STVTheme.secondary)
                            .lineLimit(1)
                    }
                    if let d = detail {
                        DetailInlineStats(detail: d)
                            .padding(.top, 2)
                    }
                }
                .padding(.bottom, 2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 2)
        }
        .frame(height: 312)
    }

    private var landscapeHero: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottom) {
                CoverView(url: cover, corner: 0, maxPixelSize: CoverPixels.hero, fallback: series.cover, a11yID: "detail.poster", showPlaceholder: false)
                    .frame(maxWidth: .infinity)
                    .frame(height: 248)
                    .clipped()
                    .liquidBackgroundExtension()
                    .modifier(StretchyTop(height: 248))
                    .overlay(
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.48), location: 0),
                                .init(color: .black.opacity(0.08), location: 0.34),
                                .init(color: .clear, location: 0.62),
                                .init(color: STVTheme.bg.opacity(0.82), location: 0.90),
                                .init(color: STVTheme.bg, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .allowsHitTesting(false)
            }
            .frame(height: 248)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    DetailSourceBadge(text: series.source.label, switchable: canSwitchSource) { showSwitchSource = true }
                    if !heroMeta.isEmpty {
                        Text(heroMeta)
                            .dsFont(13, relativeTo: .footnote)
                            .foregroundStyle(STVTheme.secondary)
                            .lineLimit(1)
                    }
                }
                Text(title)
                    .dsFont(22, .heavy, relativeTo: .title2)
                    .foregroundStyle(STVTheme.text)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .scaleEffect(reduceMotion ? 1 : (1 - 0.14 * titleCollapse), anchor: .leading)
                    .opacity(max(0, 1 - Double(titleCollapse) * 1.4))
                    .contextMenu { Button("复制剧名", systemImage: "doc.on.doc") { UIPasteboard.general.string = title } }
                if let d = detail {
                    DetailInlineStats(detail: d)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
        }
    }

    private var heroMeta: String {
        let count = detail.map { max($0.totalEps, $0.episodes.count) } ?? series.episodeCount
        let single = series.source.isLongVideo && count <= 1
        let eps: String? = {
            if let d = detail, !d.episodeLabel.isEmpty { return DS.spaced(d.episodeLabel) }
            if single { return series.duration > 0 ? Fmt.clock(series.duration) : nil }
            return count > 1 ? "全 \(count) 集" : nil
        }()
        return [eps, detail?.author].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private func portraitEditorialHero(_ d: HGSeriesDetail) -> some View {
        HStack(alignment: .center, spacing: 22) {
            CoverView(url: cover, corner: 16, maxPixelSize: CoverPixels.wide, fallback: series.cover, a11yID: "detail.poster")
                .frame(width: 172, height: 230)
                .modifier(PosterLift(corner: 16))

            VStack(alignment: .leading, spacing: 10) {
                DetailSourceBadge(text: series.source.label, switchable: canSwitchSource) { showSwitchSource = true }
                Text(title).dsFont(26, .heavy, relativeTo: .title).foregroundStyle(STVTheme.text).lineLimit(2)
                if !heroMeta.isEmpty { Text(heroMeta).dsFont(14, relativeTo: .subheadline).foregroundStyle(STVTheme.secondary).lineLimit(1) }
                DetailInlineStats(detail: d)
                HStack(spacing: 10) {
                    if d.blocks.isEmpty && d.nestedItems.isEmpty {
                        if d.isUpcoming {
                            DetailReserveButton(series: series, detail: d, height: 48)
                        } else {
                            DetailPlayButton(series: series, multi: episodes(d).count > 1, height: 48, id: "detail.play", enabled: !d.episodes.isEmpty)
                        }
                    }
                    DetailHeart(series: series, size: 48, id: "detail.favorite")
                    if canSwitchSource {
                        DetailSwitchSourceButton(size: 48, id: "detail.switchSource") { showSwitchSource = true }
                    }
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, layout.pagePadding)
        .padding(.vertical, 22)
        .background {
            CoverBackdrop(url: cover, fallback: series.cover).opacity(0.26)
                .overlay(LinearGradient(stops: [.init(color: STVTheme.bg.opacity(0.18), location: 0), .init(color: STVTheme.bg.opacity(0.76), location: 0.56),
                                               .init(color: STVTheme.bg, location: 1)], startPoint: .top, endPoint: .bottom))
        }
    }

    // MARK: - Body

    @ViewBuilder private func detailBody(_ d: HGSeriesDetail, showActions: Bool = true) -> some View {
        if showActions {
            let hidePlay = !d.blocks.isEmpty || !d.nestedItems.isEmpty
            HStack(spacing: 12) {
                if !hidePlay {
                    if d.isUpcoming {
                        DetailReserveButton(series: series, detail: d, height: 50)
                    } else {
                        DetailPlayButton(series: series, multi: episodes(d).count > 1, height: 50, id: "detail.play", enabled: !d.episodes.isEmpty)
                    }
                }
                DetailHeart(series: series, size: 50, id: "detail.favorite")
                if canSwitchSource {
                    DetailSwitchSourceButton(size: 50, id: "detail.switchSource") { showSwitchSource = true }
                }
                if hidePlay { Spacer(minLength: 0) }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .compatOnFrameMaxYBelow(96, in: .named("detail")) { out in
                if actionsOut != out { actionsOut = out }
            }
        }

        let actorNames = d.cast.isEmpty ? d.actors.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } : []
        if !d.tags.isEmpty || !actorNames.isEmpty || !d.desc.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                if !d.tags.isEmpty || !actorNames.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(d.tags, id: \.self) { t in
                                NavigationLink(value: Route.searchFor(t, source: series.source)) {
                                    HStack(spacing: 3) {
                                        Text("#")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(STVTheme.tertiary)
                                        Text(t)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(STVTheme.secondary)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(height: 24)
                                    .background(STVTheme.glass, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(STVTheme.hairline, lineWidth: 0.6))
                                    .contentShape(Rectangle().inset(by: -6))
                                }
                                .buttonStyle(PressScale())
                            }
                            ForEach(actorNames, id: \.self) { name in
                                NavigationLink(value: Route.searchFor(name, source: series.source)) {
                                    HStack(spacing: 4) {
                                        Image(systemName: "person.fill").font(.system(size: 9.5)).foregroundStyle(STVTheme.tertiary)
                                        Text(name).font(.system(size: 11.5, weight: .medium)).foregroundStyle(STVTheme.text).lineLimit(1)
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(height: 24)
                                    .background(STVTheme.glass, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(STVTheme.hairline, lineWidth: 0.6))
                                    .contentShape(Rectangle().inset(by: -6))
                                }
                                .buttonStyle(PressScale())
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    .compatScrollBounceBasedOnSize(axes: .horizontal)
                }

                if !d.desc.isEmpty && d.blocks.isEmpty {
                    intro(d.desc)
                }
            }
            .padding(.top, 16)
        }

        if !d.nestedItems.isEmpty {
            RichNestedListView(
                items: d.nestedItems,
                total: d.nestedTotal,
                hasMore: d.nestedHasMore,
                loadingMore: nestedLoadingMore,
                loadError: nestedLoadError,
                onLoadMore: { loadMoreNested() }
            )
            .padding(.top, 16)
        } else if !d.blocks.isEmpty {
            RichDetailBlocksView(
                blocks: d.blocks,
                fallbackPoster: cover,
                prefersDirect: series.source.pluginID.flatMap { PluginStore.snapshot($0)?.manifest.prefersDirect } ?? false,
                onTapImage: { lightboxImageURL = $0 },
                onTapVideo: { activeBlockVideo = $0 }
            )
            .padding(.top, 16)
        } else if showsEpisodes(d) {
            if d.lines.count > 1 { lineSection(d).padding(.top, 22) }
            VStack(alignment: .leading, spacing: 0) { episodeSection(d) }
                .padding(.top, d.lines.count > 1 ? 18 : 22)
        } else {
            if d.lines.count > 1 { lineSection(d).padding(.top, 22) }
            VStack(alignment: .leading, spacing: 0) { sourcesSection }
                .padding(.top, 22)
        }

        let shelf = d.relatedSeries.count > 1 ? d.relatedSeries : seasons
        if shelf.count > 1 { relatedShelf(shelf, currentId: d.seriesId).padding(.top, 26) }
        if !d.cast.isEmpty { castRow(d.cast).padding(.top, 24) }
    }

    private func intro(_ text: String) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            Text(trimmed)
                .font(.system(size: 14))
                .foregroundStyle(STVTheme.secondary)
                .lineSpacing(5)
                .lineLimit(introOpen ? nil : 3)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    Text(trimmed)
                        .font(.system(size: 14))
                        .lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .compatOnSize { introClamped = $0.height > 68 }
                }

            if introClamped {
                Button {
                    DS.tick()
                    withAnimation(DS.motion(DS.panel, reduce: reduceMotion)) { introOpen.toggle() }
                } label: {
                    HStack(spacing: 3) {
                        Text(introOpen ? "收起" : "展开简介")
                        Image(systemName: introOpen ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(STVTheme.accent)
                    .contentShape(Rectangle().inset(by: -8))
                }
                .buttonStyle(PressScale())
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if introClamped { withAnimation(DS.motion(DS.panel, reduce: reduceMotion)) { introOpen.toggle() } } }
        .padding(.horizontal, 20)
        .accessibilityIdentifier("detail.intro")
    }

    // MARK: - 线路 + 2行紧凑选集预览 + 全部选集半屏抽屉

    private func lineSection(_ d: HGSeriesDetail, inset: CGFloat = 20) -> some View {
        let current = d.lines.contains { $0.id == lineID } ? lineID : d.lines.first?.id
        return VStack(alignment: .leading, spacing: 10) {
            DSSectionHeader(title: "播放线路", note: "\(d.lines.count) 条可选", inset: inset)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(d.lines) { line in
                            let on = line.id == current
                            Button { pick(line) } label: {
                                CountLabel(title: line.name, count: line.episodes.count)
                            }
                            .buttonStyle(ToneChipStyle(on: on))
                            .accessibilityAddTraits(on ? .isSelected : [])
                            .accessibilityIdentifier("detail.line.\(line.id)")
                            .id(line.id)
                        }
                    }
                    .padding(.horizontal, inset)
                }
                .compatScrollBounceBasedOnSize(axes: .horizontal)
                .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("detail.lines")
    }

    private func pick(_ line: HGPlayLine) {
        guard line.id != lineID else { return }
        DS.tick()
        PlayLinePrefs.set(line.id, for: series)
        withAnimation(DS.motion(DS.select, reduce: reduceMotion)) {
            lineID = line.id
            namedEpisodes = (series.source.isLongVideo || detail?.isLive == true) && EpisodeGroups.named(line.episodes)
        }
        selectResumeGroup()
        if let d = detail, series.source.isLongVideo, line.episodes.count <= 1 {
            sources = []
            sourcesError = nil
            sourcesVerify = nil
            Task { await loadSources(d) }
        }
    }

    @ViewBuilder private func episodeSection(_ d: HGSeriesDetail) -> some View {
        let list = episodes(d)
        let cols = episodeCols
        let previewLimit = cols * 2
        let hasSheet = list.count > previewLimit
        let totalNote = max(d.lines.count > 1 ? 0 : d.totalEps, list.count)
        let sectionTitle = d.isLive ? "频道" : "选集"
        let sectionNote: String? = totalNote > 1 ? (d.isLive ? "共 \(totalNote) 个频道" : "共 \(totalNote) 集") : nil

        DSSectionHeader(title: sectionTitle, note: sectionNote, inset: 20) {
            if hasSheet {
                Button {
                    DS.tick()
                    selectResumeGroup()
                    showAllEpisodes = true
                } label: {
                    HStack(spacing: 4) {
                        Text(d.isLive ? "全部频道" : "全部选集")
                        Image(systemName: "chevron.right").font(.system(size: 10.5, weight: .bold))
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(STVTheme.accent)
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .background(STVTheme.accentSoft, in: Capsule())
                    .contentShape(Rectangle().inset(by: -6))
                }
                .buttonStyle(PressScale())
                .accessibilityIdentifier("detail.episodes.all")
            } else if list.count > 1 {
                DSOrderToggle(ascending: $ascending, id: "detail.order")
            }
        }

        if !list.isEmpty {
            DetailInlineEpisodePreview(
                series: series,
                episodes: list,
                ascending: ascending,
                named: namedEpisodes,
                columns: cols
            )
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .id("\(lineID ?? "")-\(ascending)")
        }
    }

    private func allEpisodesSheet(_ d: HGSeriesDetail) -> some View {
        let list = episodes(d)
        let ranges = EpisodeGroups.ranges(total: list.count, groupLimit: epGroupLimit)
        let g = ranges.indices.contains(group) ? group : 0
        let range = ranges.isEmpty ? EpisodeRange(0, -1) : ranges[g]
        let totalNote = max(d.lines.count > 1 ? 0 : d.totalEps, list.count)

        return DSSheet(
            title: d.isLive ? "全部频道" : "全部选集",
            subtitle: d.isLive ? "共 \(totalNote) 个频道 · 点击立即观看" : "共 \(totalNote) 集 · 点击立即播放",
            closeID: "detail.sheet.close",
            trailing: {
                if list.count > 1 {
                    DSOrderToggle(ascending: $ascending, id: "detail.order")
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                if d.lines.count > 1 {
                    let current = d.lines.contains { $0.id == lineID } ? lineID : d.lines.first?.id
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(d.lines) { line in
                                    let on = line.id == current
                                    Button { pick(line) } label: {
                                        CountLabel(title: line.name, count: line.episodes.count)
                                    }
                                    .buttonStyle(ToneChipStyle(on: on, small: true))
                                    .id(line.id)
                                }
                            }
                            .padding(.horizontal, 20)
                        }
                        .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
                    }
                    .padding(.bottom, 10)
                }

                if ranges.count > 1 {
                    let order = ascending ? Array(ranges.indices) : Array(ranges.indices.reversed())
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(order, id: \.self) { i in
                                    Button {
                                        DS.tick()
                                        withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { group = i }
                                    } label: {
                                        Text(EpisodeGroups.label(ranges[i], episodes: list))
                                    }
                                    .buttonStyle(ToneChipStyle(on: i == g, neutral: true, small: true))
                                    .accessibilityAddTraits(i == g ? .isSelected : [])
                                    .accessibilityIdentifier("detail.range.\(i)")
                                    .id(i)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 4)
                        }
                        .compatScrollBounceBasedOnSize(axes: .horizontal)
                        .onAppear { proxy.scrollTo(g, anchor: .center) }
                    }
                    .padding(.bottom, 8)
                }

                ScrollView {
                    if range.end >= range.start {
                        DetailEpisodeGrid(
                            series: series,
                            episodes: list,
                            range: range,
                            ascending: ascending,
                            named: namedEpisodes,
                            columns: episodeCols,
                            onPick: { index in
                                DS.tick()
                                pendingSheetPlayIndex = index
                                showAllEpisodes = false
                            }
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 6)
                        .padding(.bottom, 28)
                        .id("\(lineID ?? "")-\(g)-\(ascending)")
                    }
                }
            }
        } footer: { EmptyView() }
        .dsSheetChrome([.medium, .large])
    }

    // MARK: - Cast, Sources & Related Seasons

    private func castRow(_ cast: [HGCelebrity]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            DSSectionHeader(title: "主演阵容", inset: 20)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(cast) { c in
                        let cell = VStack(spacing: 0) {
                            Group {
                                if c.avatar.isEmpty {
                                    Text(String(c.name.prefix(1)))
                                        .font(.system(size: 19, weight: .semibold)).foregroundStyle(.white)
                                        .frame(width: 56, height: 56)
                                        .background(LinearGradient(colors: [STVTheme.accent, STVTheme.accentWarm], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                                } else {
                                    ActorAvatar(url: c.avatar, size: 56)
                                .continuityZoomSource("actor.\(c.id)", in: ns)
                                }
                            }
                            .overlay(Circle().strokeBorder(STVTheme.hairline, lineWidth: 0.8))
                            Text(c.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(STVTheme.text).lineLimit(1).padding(.top, 6)
                            if !c.role.isEmpty { Text(c.role).font(.system(size: 11)).foregroundStyle(STVTheme.secondary).lineLimit(1) }
                        }.frame(width: 64)
                        let pid = c.pluginID ?? series.source.pluginID
                        let canOpenPerson = !c.id.isEmpty && (pid.map { PluginRuntime.supportsCapability($0, "person") } ?? false)
                        if canOpenPerson {
                            var target = c
                            let resolvedActor: HGCelebrity = {
                                if target.pluginID == nil { target.pluginID = pid }
                                return target
                            }()
                            NavigationLink(value: Route.actor(resolvedActor)) { cell }.buttonStyle(PressScale())
                        } else if !c.name.isEmpty {
                            NavigationLink(value: Route.searchFor(c.name, source: series.source)) { cell }.buttonStyle(PressScale())
                        } else {
                            cell
                        }
                    }
                }.padding(.horizontal, 20)
            }
        }
    }

    /// 播放源 — 3 columns, clean quality + protocol badge.
    @ViewBuilder private var sourcesSection: some View {
        DSSectionHeader(title: series.source.streamSectionTitle, inset: 20).padding(.bottom, 12)
        if sources.isEmpty {
            if let sourcesError {
                Text(sourcesError).dsFont(13, relativeTo: .footnote).foregroundStyle(STVTheme.secondary).padding(.horizontal, 20)
                if let t = sourcesVerify {
                    HStack(spacing: 10) {
                        Button { verifySheet = t } label: { PillButtonLabel(title: "去验证", small: true) }
                        Button { retrySources() } label: { MiniButtonLabel(title: "重试") }
                    }
                    .buttonStyle(PressScale())
                    .padding(.horizontal, 20).padding(.top, 10)
                    .sheet(item: $verifySheet) { t in SiteVerifySheet(target: t, onDone: retrySources) }
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(0..<3, id: \.self) { _ in ShimmerBlock().frame(height: 52) }
                }.padding(.horizontal, 20)
            }
        } else {
            let current = SitePrefs.preferredStream[series.id] ?? sources.first?.id
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(sources) { s in
                    let on = s.id == current
                    NavigationLink(value: Route.play(series, 0)) {
                        let protoLabel: String = {
                            if s.kind == .hls || s.kind == .hlsAES { return "HLS" }
                            let f = (s.format ?? "").lowercased()
                            if f.contains("flv") { return "FLV" }
                            if f.contains("mp2t") || f == "ts" || f.contains("mpegts") { return "TS" }
                            if f.contains("dash") { return "DASH" }
                            return series.source.isLivePlugin ? "直播流" : "MP4"
                        }()
                        VStack(spacing: 3) {
                            Text(s.quality ?? "默认").dsFont(15, .semibold, relativeTo: .subheadline).lineLimit(1).minimumScaleFactor(0.8)
                            Text(protoLabel).font(.caption2)
                                .foregroundStyle(on ? STVTheme.accent.opacity(0.85) : STVTheme.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(on ? STVTheme.accentSoft : STVTheme.glass, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(on ? STVTheme.accentLine : STVTheme.hairline, lineWidth: on ? 1.1 : 0.6)
                        }
                        .foregroundStyle(on ? STVTheme.accent : STVTheme.text)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScale(scale: 0.97))
                    .simultaneousGesture(TapGesture().onEnded { SitePrefs.preferredStream[series.id] = s.id })
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func retrySources() {
        guard let d = detail else { return }
        CFSolver.shared.resetCooldown()
        if let pid = series.source.pluginID { PluginVerifyHost.shared.clearCooldown(for: pid) }
        sourcesError = nil
        sourcesVerify = nil
        Task { await loadSources(d) }
    }

    private func loadSources(_ d: HGSeriesDetail) async {
        guard let ep = episodes(d).first else { return }
        do {
            let r = try await Catalog.resolve(series, ep)
            sources = r.streams
            sourcesError = r.streams.isEmpty ? (r.err ?? "暂无可用播放源") : nil
            sourcesVerify = nil
        } catch { sourcesError = error.localizedDescription; sourcesVerify = error.verifyTarget }
    }

    /// `系列` shelf: 104 pt posters, the current season ringed in accent with a 当前 badge.
    @ViewBuilder private func relatedShelf(_ items: [HGSeries], currentId: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            DSSectionHeader(title: "同系列剧集", note: "共 \(items.count) 季", inset: 20) {
                NavigationLink(value: Route.searchFor(SeasonParser.parse(detail?.title ?? series.title).base, source: series.source)) {
                    MoreLabel(title: "搜全系列", icon: "magnifyingglass")
                }
                .accessibilityIdentifier("detail.series.search")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(items) { s in
                        let on = s.seriesId == currentId
                        if on { relatedPoster(s, current: true, label: SeasonStore.label(s, in: items)) }
                        else {
                            NavigationLink(value: Route.series(s)) { relatedPoster(s, current: false, label: SeasonStore.label(s, in: items)) }
                                .buttonStyle(PressScale(scale: 0.97))
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.top, 4)
            }
        }
    }

    private func relatedPoster(_ s: HGSeries, current: Bool, label: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            CoverView(url: s.cover, corner: 12, maxPixelSize: CoverPixels.poster)
                .frame(width: 104, height: 139)
                .continuityZoomSource(s.id, in: ns)
                .overlay(alignment: .topLeading) {
                    if current {
                        Text("当前").font(.system(size: 10.5, weight: .bold)).foregroundStyle(STVTheme.onAccent)
                            .padding(.horizontal, 6).frame(height: 18)
                            .background(STVTheme.accent, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(6)
                    }
                }
                .background {
                    if current {
                        RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(STVTheme.accent, lineWidth: 2).padding(-4)
                    }
                }
            Text(s.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(STVTheme.text).lineLimit(1).padding(.top, 8)
            Text([label, s.episodeCount > 0 ? "\(s.episodeCount) 集" : nil].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11)).foregroundStyle(STVTheme.secondary).lineLimit(1).padding(.top, 2)
        }
        .frame(width: 104, alignment: .leading)
    }

    /// Once per loaded detail: remembered line, episode naming, resume group.
    private func settle() {
        guard let d = detail else { return }
        if lineID == nil, let id = PlayLinePrefs.preferred(series), d.lines.contains(where: { $0.id == id }) { lineID = id }
        namedEpisodes = (series.source.isLongVideo || d.isLive) && EpisodeGroups.named(episodes(d))
        selectResumeGroup()
    }

    private func selectResumeGroup() {
        guard let d = detail, let r = LibraryStore.shared.progress(for: series) else { return }
        let ranges = EpisodeGroups.ranges(total: episodes(d).count, groupLimit: epGroupLimit)
        if let i = ranges.firstIndex(where: { r.episodeIndex >= $0.start && r.episodeIndex <= $0.end }) {
            group = i
        }
    }

    private var availableSwitchTargets: [DramaSource] {
        guard !series.source.isLivePlugin, detail?.isLive != true else { return [] }
        return SourceGate.shared.vodSwitchSources.filter { $0 != series.source }
    }

    private var canSwitchSource: Bool {
        !availableSwitchTargets.isEmpty
    }

    private func switchToSourceSeries(_ target: HGSeries) {
        if let curProg = LibraryStore.shared.progress(for: series),
           LibraryStore.shared.progress(for: target) == nil {
            LibraryStore.shared.record(
                target,
                index: max(0, curProg.episodeNumber - 1),
                ep: max(1, curProg.episodeNumber),
                seconds: curProg.seconds,
                duration: curProg.duration
            )
        }
        showSwitchSource = false
        activeSeriesOverride = target
        detail = nil
        error = nil
        group = 0
        lineID = nil
        namedEpisodes = false
        seasons = []
        sources = []
        sourcesError = nil
        sourcesVerify = nil
        nestedLoadingMore = false
        nestedLoadError = nil
        Task { await load() }
    }

    private func load() async {
        nestedLoadingMore = false
        nestedLoadError = nil
        do {
            let d = try await Catalog.detail(series)
            detail = d
            error = nil
            settle()
            if Catalog.effectiveSource(for: series.source) == .hongguo {
                let i = LibraryStore.shared.progress(for: series)?.episodeIndex ?? 0
                if d.episodes.indices.contains(i) { HongguoClient.shared.prefetch(vids: [d.episodes[i].vid]) }
                if let e = await Catalog.enriched(series, d), detail?.seriesId == e.seriesId { detail = e }
            }
        } catch { self.error = error }
    }

    private func loadMoreNested() {
        guard !nestedLoadingMore, let current = detail, current.nestedHasMore else { return }
        let sid = current.seriesId
        let targetSeries = series
        nestedLoadingMore = true
        nestedLoadError = nil
        Task {
            do {
                let updated = try await Catalog.detailNextPage(targetSeries, current: current)
                if detail?.seriesId == sid {
                    detail = updated
                }
            } catch {
                if detail?.seriesId == sid {
                    nestedLoadError = error.localizedDescription
                }
            }
            if detail?.seriesId == sid {
                nestedLoadingMore = false
            }
        }
    }
}

// MARK: - Editorial Header Badges & Metrics

private struct DetailSourceBadge: View {
    let text: String
    var switchable: Bool = false
    var onSwitch: (() -> Void)? = nil

    var body: some View {
        let label = HStack(spacing: 5) {
            Circle().fill(STVTheme.accent).frame(width: 5, height: 5)
            Text(text).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            if switchable {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 9.5, weight: .bold))
            }
        }
        .foregroundStyle(STVTheme.accent)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(STVTheme.accentSoft, in: Capsule())
        .overlay(Capsule().strokeBorder(STVTheme.accentLine.opacity(0.45), lineWidth: 0.6))

        if switchable, let onSwitch {
            Button {
                DS.tick()
                onSwitch()
            } label: {
                label.contentShape(Rectangle().inset(by: -6))
            }
            .buttonStyle(PressScale())
            .accessibilityLabel("\(text)，点击换源")
            .accessibilityIdentifier("detail.sourceBadge")
        } else {
            label
        }
    }
}

private struct DetailSwitchSourceButton: View {
    var size: CGFloat = 50
    var floating: Bool = false
    var id = "detail.switchSource"
    let action: () -> Void

    var body: some View {
        Button {
            DS.tick()
            action()
        } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 17.5, weight: .semibold))
                .foregroundStyle(STVTheme.text)
                .frame(width: size, height: size)
                .ymControlSurface(Circle(), floating: floating)
                .contentShape(Circle())
        }
        .buttonStyle(GlassPress())
        .accessibilityLabel("换源")
        .accessibilityIdentifier(id)
    }
}

private struct DetailSourceSwitchSheet: View {
    let currentSeries: HGSeries
    let currentTitle: String
    let currentEpisodeCount: Int
    let onSelect: (HGSeries) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var candidates: [HGSeries] = []
    @State private var searchedCount = 0
    @State private var totalSources = 0

    private func sourceLabel(_ s: DramaSource) -> String {
        SourceGate.shared.displayLabel(for: "site:" + s.rawValue, fallback: s.label)
    }

    private func matchTier(for item: HGSeries, targetNorm: String) -> Int {
        guard !targetNorm.isEmpty else { return 2 }
        let candNorm = SearchResultGrouper.normalizeTitle(item.title)
        if candNorm == targetNorm { return 0 }
        if min(candNorm.count, targetNorm.count) >= 2 &&
            (candNorm.contains(targetNorm) || targetNorm.contains(candNorm)) {
            return 1
        }
        return 2
    }

    var body: some View {
        DSSheet(
            "换源",
            subtitle: loading
                ? "正在搜索其他已启用片源（\(searchedCount)/\(max(totalSources, 1))）…"
                : "当前：\(sourceLabel(currentSeries.source)) · 找到 \(candidates.count) 个候选片源",
            onClose: { dismiss() }
        ) {
            Group {
                if loading && candidates.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("正在并发搜索「\(currentTitle)」…")
                            .dsFont(13, relativeTo: .footnote)
                            .foregroundStyle(STVTheme.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.vertical, 48)
                } else if candidates.isEmpty {
                    DSEmptyState(
                        "其他片源暂无同名结果",
                        systemImage: "arrow.triangle.2.circlepath",
                        message: "已搜索 \(totalSources) 个已启用片源，未找到「\(currentTitle)」的其他源。"
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.vertical, 36)
                } else {
                    let targetNorm = SearchResultGrouper.normalizeTitle(currentTitle)
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(candidates, id: \.id) { item in
                                let tier = matchTier(for: item, targetNorm: targetNorm)
                                let extraEps = (currentEpisodeCount > 0 && item.episodeCount > currentEpisodeCount)
                                    ? (item.episodeCount - currentEpisodeCount)
                                    : 0
                                Button {
                                    DS.tick()
                                    onSelect(item)
                                } label: {
                                    HStack(spacing: 12) {
                                        CoverView(url: item.cover, corner: 10, maxPixelSize: CoverPixels.thumb)
                                            .frame(width: 54, height: 72)
                                        VStack(alignment: .leading, spacing: 5) {
                                            HStack(spacing: 6) {
                                                Text(sourceLabel(item.source))
                                                    .font(.system(size: 11, weight: .bold))
                                                    .foregroundStyle(STVTheme.accent)
                                                    .padding(.horizontal, 7)
                                                    .frame(height: 20)
                                                    .background(STVTheme.accentSoft, in: Capsule())
                                                if extraEps > 0 {
                                                    Text("多 \(extraEps) 集")
                                                        .font(.system(size: 10.5, weight: .bold))
                                                        .foregroundStyle(STVTheme.onAccent)
                                                        .padding(.horizontal, 7)
                                                        .frame(height: 20)
                                                        .background(STVTheme.accent, in: Capsule())
                                                } else if tier == 0 {
                                                    Text("同名")
                                                        .font(.system(size: 10.5, weight: .semibold))
                                                        .foregroundStyle(STVTheme.secondary)
                                                        .padding(.horizontal, 6)
                                                        .frame(height: 20)
                                                        .background(STVTheme.glass, in: Capsule())
                                                }
                                            }
                                            Text(item.title)
                                                .dsFont(15, .semibold, relativeTo: .subheadline)
                                                .foregroundStyle(STVTheme.text)
                                                .lineLimit(1)
                                            let metaParts = [
                                                item.episodeCount > 0 ? "共 \(item.episodeCount) 集" : nil,
                                                item.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                                                item.author?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                                            ].compactMap { $0 }
                                            if !metaParts.isEmpty {
                                                Text(metaParts.joined(separator: " · "))
                                                    .dsFont(12, relativeTo: .caption)
                                                    .foregroundStyle(STVTheme.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer(minLength: 4)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(STVTheme.tertiary)
                                    }
                                    .padding(12)
                                    .background(STVTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(STVTheme.hairline, lineWidth: 0.7)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(PressScale(scale: 0.98))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                }
            }
            .task(id: currentSeries.id) {
                await runSearch()
            }
        }
    }

    private func runSearch() async {
        let kw = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let targets = Array(
            SourceGate.shared.vodSwitchSources
                .filter { $0 != currentSeries.source }
                .prefix(12)
        )
        totalSources = targets.count
        searchedCount = 0
        guard !kw.isEmpty, !targets.isEmpty else {
            loading = false
            candidates = []
            return
        }
        loading = true
        let targetNorm = SearchResultGrouper.normalizeTitle(kw)
        await withTaskGroup(of: [HGSeries].self) { group in
            for src in targets {
                group.addTask {
                    if src.pluginID != nil {
                        return (try? await JSVideoProvider(source: src).search(kw, page: 1, cursor: nil).items) ?? []
                    } else if let p = Sites.provider(src) {
                        return (try? await p.search(kw, page: 1).items) ?? []
                    }
                    return []
                }
            }
            var collected: [HGSeries] = []
            var seen = Set<String>()
            for await batch in group {
                searchedCount += 1
                for item in batch where item.id != currentSeries.id && seen.insert(item.id).inserted {
                    collected.append(item)
                }
                let ranked = collected.sorted { a, b in
                    let ta = matchTier(for: a, targetNorm: targetNorm)
                    let tb = matchTier(for: b, targetNorm: targetNorm)
                    if ta != tb { return ta < tb }
                    if a.episodeCount != b.episodeCount { return a.episodeCount > b.episodeCount }
                    return false
                }
                let exactOrSub = ranked.filter { matchTier(for: $0, targetNorm: targetNorm) <= 1 }
                candidates = Array((exactOrSub.isEmpty ? ranked : exactOrSub).prefix(24))
            }
        }
        loading = false
    }
}

/// Borderless inline metrics strip replacing the old 1/3-width lopsided stats card (0 height when empty).
private struct DetailInlineStats: View {
    let detail: HGSeriesDetail

    private struct Metric {
        let icon: String?
        let tint: Color
        let value: String
        let unit: String
    }

    private var metrics: [Metric] {
        var out: [Metric] = []
        if detail.rating > 0 {
            out.append(Metric(icon: "star.fill", tint: STVTheme.gold, value: String(format: "%.1f", detail.rating), unit: "分"))
        }
        if !detail.hotText.isEmpty {
            out.append(Metric(icon: "flame.fill", tint: STVTheme.accentWarm, value: DS.spaced(detail.hotText), unit: "热度"))
        }
        if detail.favoriteCount > 0 {
            out.append(Metric(icon: nil, tint: STVTheme.secondary, value: DS.count(detail.favoriteCount), unit: "收藏"))
        }
        return out
    }

    var body: some View {
        let items = metrics
        if !items.isEmpty {
            HStack(spacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, m in
                    if idx > 0 {
                        Rectangle().fill(STVTheme.hairline).frame(width: 1, height: 11)
                    }
                    HStack(spacing: 3) {
                        if let icon = m.icon {
                            Image(systemName: icon).font(.system(size: 11, weight: .bold)).foregroundStyle(m.tint)
                        }
                        Text(m.value).font(.system(size: 13, weight: .bold).monospacedDigit()).foregroundStyle(STVTheme.text)
                        Text(m.unit).font(.system(size: 11.5)).foregroundStyle(STVTheme.secondary)
                    }
                    .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("detail.stats")
        }
    }
}

// MARK: - Leaves Observing LibraryStore
// Playback writes progress every few seconds; only these leaf views re-render.

private struct RichNestedListView: View {
    let items: [HGSeries]
    var total: Int = 0
    var hasMore: Bool = false
    var loadingMore: Bool = false
    var loadError: String? = nil
    var onLoadMore: () -> Void = {}
    @State private var gridMode: Bool = true
    @Environment(\.layoutMetrics) private var layout

    private var displayTotal: Int { max(total, items.count) }

    private var badgeText: String {
        if hasMore && displayTotal > items.count {
            return "已加载 \(items.count) / 共 \(displayTotal) 部"
        }
        return "共 \(displayTotal) 部"
    }

    private var prefersLandscape: Bool {
        let sample = items.prefix(8)
        let landscapeCount = sample.filter { $0.isLandscapeCover || $0.source.isLongVideo }.count
        return landscapeCount >= max(1, (sample.count + 1) / 2)
    }

    private func maybeTriggerLoadMore(index: Int) {
        guard hasMore, !loadingMore, loadError == nil else { return }
        if index >= max(0, items.count - 4) {
            onLoadMore()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("作品列表")
                    .dsFont(17, .bold, relativeTo: .headline)
                    .foregroundStyle(STVTheme.text)
                Text(badgeText)
                    .dsFont(12, .semibold, relativeTo: .caption)
                    .foregroundStyle(STVTheme.secondary)
                    .padding(.horizontal, 9).padding(.vertical, 3.5)
                    .background(STVTheme.glass, in: Capsule())
                Spacer(minLength: 0)
                Button {
                    DS.tick()
                    withAnimation(DS.select) { gridMode.toggle() }
                } label: {
                    Image(systemName: gridMode ? "list.bullet" : "square.grid.2x2")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(STVTheme.secondary)
                        .frame(width: 34, height: 34)
                        .background(STVTheme.glass, in: Circle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel(gridMode ? "切换为列表视图" : "切换为海报网格视图")
            }

            if gridMode {
                let isWide = prefersLandscape
                let colsCount: Int = {
                    if layout.tier == .expanded { return isWide ? 4 : 5 }
                    if layout.tier == .medium { return isWide ? 3 : 4 }
                    return isWide ? 2 : 3
                }()
                let cols = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: colsCount)
                LazyVGrid(columns: cols, spacing: 16) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        NavigationLink(value: Route.series(item)) {
                            VStack(alignment: .leading, spacing: 6) {
                                let sub = item.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                let meta = sub.isEmpty ? Fmt.meta(item) : sub
                                let badge = meta.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? ""
                                ZStack(alignment: .bottomTrailing) {
                                    CoverView(
                                        url: item.cover,
                                        corner: 12,
                                        maxPixelSize: CoverPixels.wide,
                                        fallback: item.cover
                                    )
                                    .aspectRatio(isWide ? 16 / 9 : 3 / 4, contentMode: .fit)
                                    .frame(maxWidth: .infinity)
                                    if !badge.isEmpty && badge.count <= 12 {
                                        Text(badge)
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6).padding(.vertical, 2.5)
                                            .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                            .padding(6)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(STVTheme.cardBorder, lineWidth: 0.6))

                                Text(item.title)
                                    .dsFont(13.5, .semibold, relativeTo: .subheadline)
                                    .foregroundStyle(STVTheme.text)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)

                                if !meta.isEmpty {
                                    Text(meta)
                                        .dsFont(11.5, relativeTo: .caption)
                                        .foregroundStyle(STVTheme.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScale(scale: 0.98))
                        .onAppear { maybeTriggerLoadMore(index: idx) }
                    }
                }
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        NavigationLink(value: Route.series(item)) {
                            HStack(alignment: .center, spacing: 12) {
                                if !item.cover.isEmpty {
                                    CoverView(url: item.cover, corner: 10, maxPixelSize: CoverPixels.wide, fallback: item.cover)
                                        .frame(width: 136, height: 80)
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.title)
                                        .dsFont(14.5, .semibold, relativeTo: .subheadline)
                                        .foregroundStyle(STVTheme.text)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    let sub = item.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                    let meta = sub.isEmpty ? Fmt.meta(item) : sub
                                    if !meta.isEmpty {
                                        Text(meta)
                                            .dsFont(12, relativeTo: .caption)
                                            .foregroundStyle(STVTheme.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(10)
                            .background(STVTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(STVTheme.cardBorder, lineWidth: 0.7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScale(scale: 0.985))
                        .onAppear { maybeTriggerLoadMore(index: idx) }
                    }
                }
            }

            if loadingMore {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载更多…")
                        .dsFont(12.5, .medium, relativeTo: .caption)
                        .foregroundStyle(STVTheme.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else if let loadError, hasMore {
                Button {
                    DS.tick()
                    onLoadMore()
                } label: {
                    Text("\(loadError) · 点击重试")
                        .dsFont(12.5, .semibold, relativeTo: .caption)
                        .foregroundStyle(STVTheme.secondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(STVTheme.glass, in: Capsule())
                }
                .buttonStyle(PressScale())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } else if hasMore {
                Button {
                    DS.tick()
                    onLoadMore()
                } label: {
                    Text("加载更多")
                        .dsFont(12.5, .semibold, relativeTo: .caption)
                        .foregroundStyle(STVTheme.accent)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(STVTheme.accentSoft, in: Capsule())
                }
                .buttonStyle(PressScale())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .onAppear { onLoadMore() }
            } else if items.count > 24 {
                Text("已加载全部 \(items.count) 部")
                    .dsFont(12, relativeTo: .caption)
                    .foregroundStyle(STVTheme.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
        }
        .padding(.horizontal, 20)
    }
}

private struct RichDetailBlocksView: View {
    let blocks: [HGDetailBlock]
    let fallbackPoster: String
    var prefersDirect: Bool = false
    let onTapImage: (String) -> Void
    let onTapVideo: (HGDetailBlock) -> Void
    @State private var activeInlinePlayerID: String? = nil

    private enum RenderItem: Identifiable {
        case single(HGDetailBlock)
        case videoGroup(id: String, variants: [HGDetailBlock])
        var id: String {
            switch self {
            case .single(let b): return b.id
            case .videoGroup(let id, _): return id
            }
        }
    }

    /// Merges consecutive `.video` blocks sharing the same poster (e.g. HLS / H265 / MP4 lines of one clip)
    /// into a single inline player with line switcher, while keeping distinct clips separate.
    private var renderItems: [RenderItem] {
        var out: [RenderItem] = []
        var i = 0
        while i < blocks.count {
            let blk = blocks[i]
            if case .video(_, _, let poster, _, _) = blk.kind {
                var group = [blk]
                var j = i + 1
                while j < blocks.count {
                    if case .video(_, _, let nextPoster, _, _) = blocks[j].kind, nextPoster == poster {
                        group.append(blocks[j])
                        j += 1
                    } else {
                        break
                    }
                }
                out.append(.videoGroup(id: "vg-\(blk.id)", variants: group))
                i = j
            } else {
                out.append(.single(blk))
                i += 1
            }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(renderItems) { item in
                switch item {
                case .videoGroup(let groupID, let variants):
                    InlineBlockVideoPlayer(
                        groupID: groupID,
                        variants: variants,
                        fallbackPoster: fallbackPoster,
                        prefersDirect: prefersDirect,
                        activePlayerID: $activeInlinePlayerID,
                        onFullscreen: { blk in
                            activeInlinePlayerID = nil
                            onTapVideo(blk)
                        }
                    )
                case .single(let block):
                    switch block.kind {
                    case .text(let text, let heading):
                        Text(text)
                            .dsFont(heading ? 18 : 15, heading ? .bold : .regular, relativeTo: heading ? .headline : .body)
                            .foregroundStyle(heading ? STVTheme.text : STVTheme.secondary)
                            .lineSpacing(heading ? 3 : 6)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, heading ? 6 : 0)

                    case .image(let url, let caption):
                        VStack(alignment: .leading, spacing: 6) {
                            MangaPageImage(url: url, onTap: {
                                DS.tick()
                                onTapImage(url)
                            })
                                .id(url)
                                .frame(maxWidth: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(STVTheme.cardBorder, lineWidth: 0.6))
                            if let caption, !caption.isEmpty {
                                Text(caption)
                                    .dsFont(12.5, relativeTo: .caption)
                                    .foregroundStyle(STVTheme.tertiary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }

                    case .audio(let url, let format, let poster, let headers, let caption):
                        InlineBlockAudioPlayer(
                            blockID: block.id,
                            url: url,
                            format: format,
                            poster: poster ?? fallbackPoster,
                            headers: headers,
                            caption: caption,
                            prefersDirect: prefersDirect,
                            activePlayerID: $activeInlinePlayerID
                        )

                    case .video:
                        EmptyView()
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .onDisappear { activeInlinePlayerID = nil }
    }
}

/// Inline 16:9 video player for rich detail blocks: stays on cover until tapped, then plays in-place
/// via LocalHLSProxy + AVPlayer with play/pause, seek, mute, line switcher, and fullscreen handoff.
private struct InlineBlockVideoPlayer: View {
    let groupID: String
    let variants: [HGDetailBlock]
    let fallbackPoster: String
    let prefersDirect: Bool
    @Binding var activePlayerID: String?
    let onFullscreen: (HGDetailBlock) -> Void

    @State private var selectedIndex: Int = 0
    @State private var player: AVPlayer? = nil
    @State private var proxyToken: String? = nil
    @State private var timeObserver: Any? = nil
    @State private var isPlaying: Bool = false
    @State private var isMuted: Bool = false
    @State private var isBuffering: Bool = false
    @State private var currentSec: Double = 0
    @State private var durationSec: Double = 0
    @State private var showControls: Bool = true
    @State private var errorMsg: String? = nil

    private var isActive: Bool { activePlayerID == groupID }
    private var currentBlock: HGDetailBlock { variants[min(selectedIndex, max(0, variants.count - 1))] }
    private var currentMeta: (url: String, format: String, poster: String?, headers: [String: String], caption: String?) {
        if case .video(let u, let fmt, let p, let h, let c) = currentBlock.kind {
            return (u, fmt, p, h, c)
        }
        return ("", "mp4", nil, [:], nil)
    }

    private func lineLabel(for blk: HGDetailBlock, index: Int) -> String {
        if case .video(_, let fmt, _, _, let cap) = blk.kind {
            if let cap, !cap.isEmpty {
                let head = cap.components(separatedBy: "/").first?.trimmingCharacters(in: .whitespaces) ?? cap
                if !head.isEmpty && head.count <= 14 { return head }
            }
            return "\(fmt.uppercased()) \(index + 1)"
        }
        return "线路 \(index + 1)"
    }

    var body: some View {
        let meta = currentMeta
        let posterURL = (meta.poster?.isEmpty == false ? meta.poster! : fallbackPoster)
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                if isActive, let player {
                    InlineAVPlayerLayerView(player: player)
                        .background(Color.black)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.18)) { showControls.toggle() }
                        }

                    if isBuffering {
                        ProgressView().tint(.white).scaleEffect(1.1)
                    }
                    if let errorMsg {
                        VStack(spacing: 8) {
                            Text(errorMsg).font(.system(size: 12.5)).foregroundStyle(.white).multilineTextAlignment(.center)
                            HStack(spacing: 10) {
                                Button("重试") { startPlayback() }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(.white, in: Capsule())
                                Button("全屏播放") { onFullscreen(currentBlock) }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(.white.opacity(0.2), in: Capsule())
                            }
                        }
                        .padding(14)
                        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if showControls && errorMsg == nil {
                        VStack {
                            HStack {
                                Text(meta.format.uppercased())
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(.black.opacity(0.55), in: Capsule())
                                Spacer()
                                Button {
                                    isMuted.toggle()
                                    player.isMuted = isMuted
                                } label: {
                                    Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 30, height: 30)
                                        .background(.black.opacity(0.5), in: Circle())
                                }
                                Button {
                                    DS.tick()
                                    onFullscreen(currentBlock)
                                } label: {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 30, height: 30)
                                        .background(.black.opacity(0.5), in: Circle())
                                }
                            }
                            .padding(.horizontal, 10).padding(.top, 10)

                            Spacer()

                            HStack(spacing: 10) {
                                Button {
                                    if isPlaying {
                                        player.pause()
                                        isPlaying = false
                                    } else {
                                        player.play()
                                        isPlaying = true
                                    }
                                } label: {
                                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 30, height: 30)
                                }

                                Text(Fmt.clock(Int(currentSec)))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.9))

                                Slider(
                                    value: Binding(
                                        get: { durationSec > 0 ? min(currentSec, durationSec) : 0 },
                                        set: { v in
                                            currentSec = v
                                            player.seek(to: CMTime(seconds: v, preferredTimescale: 600))
                                        }
                                    ),
                                    in: 0...max(durationSec, 1)
                                )
                                .tint(STVTheme.accent)

                                Text(Fmt.clock(Int(durationSec)))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(
                                LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                            )
                        }
                    }
                } else {
                    Button {
                        DS.tick()
                        activePlayerID = groupID
                        startPlayback()
                    } label: {
                        ZStack {
                            CoverView(url: posterURL, corner: 14, maxPixelSize: CoverPixels.hero)
                                .aspectRatio(16 / 9, contentMode: .fit)
                                .frame(maxWidth: .infinity)
                            Color.black.opacity(0.28)
                            Image(systemName: "play.fill")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                        }
                        .overlay(alignment: .topTrailing) {
                            let badge = variants.count > 1 ? "\(meta.format.uppercased()) · \(variants.count) 线路" : meta.format.uppercased()
                            Text(badge)
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8).padding(.vertical, 3.5)
                                .background(.black.opacity(0.6), in: Capsule())
                                .padding(10)
                        }
                    }
                    .buttonStyle(PressScale(scale: 0.985))
                    .accessibilityLabel(meta.caption ?? "点击播放视频")
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(STVTheme.cardBorder, lineWidth: 0.8))

            if variants.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(variants.enumerated()), id: \.offset) { idx, blk in
                            let on = idx == selectedIndex
                            Button {
                                guard idx != selectedIndex else { return }
                                DS.tick()
                                selectedIndex = idx
                                if isActive { startPlayback() }
                            } label: {
                                Text(lineLabel(for: blk, index: idx))
                                    .font(.system(size: 12, weight: on ? .semibold : .medium))
                                    .foregroundStyle(on ? STVTheme.onAccent : STVTheme.secondary)
                                    .padding(.horizontal, 11).padding(.vertical, 5)
                                    .background(on ? STVTheme.accent : STVTheme.glass, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if let cap = meta.caption, !cap.isEmpty {
                Text(cap)
                    .dsFont(12.5, relativeTo: .caption)
                    .foregroundStyle(STVTheme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .compatOnChange(of: activePlayerID) { next in
            if next != groupID { teardown() }
        }
        .onDisappear { teardown() }
    }

    private func startPlayback() {
        teardown()
        let meta = currentMeta
        guard let rawURL = URL(string: meta.url) else {
            errorMsg = "视频地址无效"
            return
        }
        let isHLS = meta.format.lowercased() == "hls" || meta.url.lowercased().contains(".m3u8")
        var playURL = rawURL
        var assetOptions: [String: Any] = [:]
        if isHLS,
           let proxied = LocalHLSProxy.shared.playlistURL(meta.url, headers: meta.headers, strip: false, budget: 0, direct: prefersDirect),
           let pu = URL(string: proxied) {
            proxyToken = LocalHLSProxy.token(of: proxied)
            playURL = pu
        } else if prefersDirect,
                  let proxied = LocalHLSProxy.shared.mp4URL(meta.url, headers: meta.headers, budget: 0, direct: true),
                  let pu = URL(string: proxied) {
            proxyToken = LocalHLSProxy.token(of: proxied)
            playURL = pu
        } else if !meta.headers.isEmpty {
            assetOptions["AVURLAssetHTTPHeaderFieldsKey"] = meta.headers
        }

        let asset = AVURLAsset(url: playURL, options: assetOptions)
        let item = AVPlayerItem(asset: asset)
        let av = AVPlayer(playerItem: item)
        av.isMuted = isMuted
        self.player = av
        self.isBuffering = true
        self.errorMsg = nil
        self.showControls = true
        let obs = av.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.4, preferredTimescale: 600), queue: .main) { t in
            let sec = t.seconds
            if sec.isFinite && sec >= 0 { currentSec = sec }
            if let dur = av.currentItem?.duration.seconds, dur.isFinite && dur > 0 { durationSec = dur }
            isPlaying = av.timeControlStatus == .playing
            isBuffering = av.timeControlStatus == .waitingToPlayAtSpecifiedRate
            if av.currentItem?.status == .failed {
                errorMsg = av.currentItem?.error?.localizedDescription ?? "无法播放，可尝试切换线路或全屏播放"
                isBuffering = false
            }
        }
        self.timeObserver = obs
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        av.play()
        isPlaying = true
    }

    private func teardown() {
        if let obs = timeObserver, let p = player { p.removeTimeObserver(obs) }
        timeObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        if let tok = proxyToken {
            LocalHLSProxy.shared.release(tok)
            proxyToken = nil
        }
        isPlaying = false
        isBuffering = false
        currentSec = 0
        durationSec = 0
        errorMsg = nil
    }
}

private struct InlineAVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        return v
    }
    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player { uiView.playerLayer.player = player }
    }
    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

private struct InlineBlockAudioPlayer: View {
    let blockID: String
    let url: String
    let format: String
    let poster: String
    let headers: [String: String]
    let caption: String?
    let prefersDirect: Bool
    @Binding var activePlayerID: String?

    @State private var player: AVPlayer? = nil
    @State private var proxyToken: String? = nil
    @State private var timeObserver: Any? = nil
    @State private var isPlaying: Bool = false
    @State private var currentSec: Double = 0
    @State private var durationSec: Double = 0

    private var isActive: Bool { activePlayerID == blockID }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                DS.tick()
                if isActive, let p = player {
                    if isPlaying { p.pause(); isPlaying = false } else { p.play(); isPlaying = true }
                } else {
                    activePlayerID = blockID
                    startAudio()
                }
            } label: {
                Image(systemName: (isActive && isPlaying) ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(STVTheme.onAccent)
                    .frame(width: 40, height: 40)
                    .background(STVTheme.accent, in: Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 4) {
                Text(caption?.isEmpty == false ? caption! : "音频 · \(format.uppercased())")
                    .dsFont(13.5, .semibold, relativeTo: .subheadline)
                    .foregroundStyle(STVTheme.text)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(Fmt.clock(Int(currentSec)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(STVTheme.tertiary)
                    Slider(
                        value: Binding(
                            get: { durationSec > 0 ? min(currentSec, durationSec) : 0 },
                            set: { v in
                                currentSec = v
                                player?.seek(to: CMTime(seconds: v, preferredTimescale: 600))
                            }
                        ),
                        in: 0...max(durationSec, 1)
                    )
                    .tint(STVTheme.accent)
                    Text(Fmt.clock(Int(durationSec)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(STVTheme.tertiary)
                }
            }
        }
        .padding(12)
        .dsCard(16)
        .compatOnChange(of: activePlayerID) { next in
            if next != blockID { teardown() }
        }
        .onDisappear { teardown() }
    }

    private func startAudio() {
        teardown()
        guard let rawURL = URL(string: url) else { return }
        let isHLS = format.lowercased() == "hls" || url.lowercased().contains(".m3u8")
        var playURL = rawURL
        var opts: [String: Any] = [:]
        if isHLS,
           let proxied = LocalHLSProxy.shared.playlistURL(url, headers: headers, strip: false, budget: 0, direct: prefersDirect),
           let pu = URL(string: proxied) {
            proxyToken = LocalHLSProxy.token(of: proxied)
            playURL = pu
        } else if !headers.isEmpty {
            opts["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let av = AVPlayer(playerItem: AVPlayerItem(asset: AVURLAsset(url: playURL, options: opts)))
        player = av
        timeObserver = av.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.4, preferredTimescale: 600), queue: .main) { t in
            if t.seconds.isFinite && t.seconds >= 0 { currentSec = t.seconds }
            if let dur = av.currentItem?.duration.seconds, dur.isFinite && dur > 0 { durationSec = dur }
            isPlaying = av.timeControlStatus == .playing
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        av.play()
        isPlaying = true
    }

    private func teardown() {
        if let obs = timeObserver, let p = player { p.removeTimeObserver(obs) }
        timeObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        if let tok = proxyToken { LocalHLSProxy.shared.release(tok); proxyToken = nil }
        isPlaying = false
        currentSec = 0
        durationSec = 0
    }
}

private struct RichBlockLightboxView: View {
    let images: [String]
    let onDismiss: () -> Void
    @State private var index: Int
    @State private var scale: CGFloat = 1.0

    init(images: [String], initialURL: String, onDismiss: @escaping () -> Void) {
        self.images = images
        self.onDismiss = onDismiss
        _index = State(initialValue: images.firstIndex(of: initialURL) ?? 0)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            TabView(selection: $index) {
                ForEach(Array(images.enumerated()), id: \.offset) { idx, imgURL in
                    CoverView(url: imgURL, corner: 0, maxPixelSize: CoverPixels.hero)
                        .scaledToFit()
                        .scaleEffect(idx == index ? scale : 1.0)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { scale = min(max($0, 1.0), 4.0) }
                                .onEnded { _ in if scale < 1.05 { withAnimation(DS.select) { scale = 1.0 } } }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(DS.select) { scale = scale > 1.5 ? 1.0 : 2.2 }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .compatOnChange(of: index) { _ in scale = 1.0 }

            HStack {
                if images.count > 1 {
                    Text("\(index + 1) / \(images.count)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.black.opacity(0.55), in: Capsule())
                }
                Spacer()
                Button { onDismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(.black.opacity(0.6), in: Circle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("关闭预览")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
    }
}

/// Cinema primary CTA with embedded progress bar:
/// - Light Mode (both themes): harmonious brand accent fill (botanical olive in Doodle, Apple Blue in Liquid Glass)
///   with crisp white text so it never sits like a heavy black brick on light surfaces.
/// - Dark Mode: luminous white ink pill in Doodle, brand accent glass pill in Liquid Glass.
/// Primary reservation CTA for upcoming / unlaunched series (e.g. Hongguo next season):
/// syncs with the plugin's official bookshelf via `LibraryStore` and arms a local calendar reminder via `UpcomingNotifier`.
private struct DetailReserveButton: View {
    let series: HGSeries
    let detail: HGSeriesDetail
    var height: CGFloat = 50
    @ObservedObject private var library = LibraryStore.shared
    @ObservedObject private var notifier = UpcomingNotifier.shared
    @State private var toastMsg: String? = nil

    private var reserved: Bool {
        library.isFavorite(series) || notifier.isReserved(series.id)
    }

    private var buttonTitle: String {
        if reserved {
            if let date = detail.releaseDateLabel { return "已预约 · \(date)" }
            return "已预约上线提醒"
        } else {
            if let date = detail.releaseDateLabel { return "预约 · \(date)" }
            return "预约上线提醒"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                DS.tick()
                if reserved {
                    if library.isFavorite(series) { library.toggleFavorite(series) }
                    notifier.cancel(series.id)
                    showToast("已取消预约及上线提醒")
                } else {
                    if !library.isFavorite(series) { library.toggleFavorite(series) }
                    Task {
                        let msg = await notifier.reserve(series: series, releaseTime: detail.effectiveReleaseTime)
                        showToast(msg)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: reserved ? "bell.badge.fill" : "bell.badge")
                        .font(.system(size: 15, weight: .bold))
                    Text(buttonTitle)
                        .font(.system(size: 15, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .foregroundStyle(reserved ? STVTheme.accent : STVTheme.onAccent)
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(
                    Capsule(style: .continuous)
                        .fill(reserved ? STVTheme.accentSoft : STVTheme.accent)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(reserved ? STVTheme.accentLine : Color.clear, lineWidth: 1)
                )
            }
            .buttonStyle(PressScale())
            .accessibilityLabel(reserved ? "取消预约上线提醒" : "预约上线提醒")

            if let toastMsg {
                Text(toastMsg)
                    .dsFont(12, relativeTo: .caption)
                    .foregroundStyle(STVTheme.secondary)
                    .transition(.opacity)
            }
        }
    }

    private func showToast(_ msg: String) {
        withAnimation(.easeOut(duration: 0.2)) { toastMsg = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
            if toastMsg == msg {
                withAnimation(.easeOut(duration: 0.25)) { toastMsg = nil }
            }
        }
    }
}

private struct DetailPlayButton: View {
    let series: HGSeries
    let multi: Bool
    var height: CGFloat = 50
    var expand = true
    var floating = false
    var id: String? = nil
    var enabled = true
    @ObservedObject private var library = LibraryStore.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.appVisualTheme) private var visualTheme

    private var resume: WatchProgress? { series.source.isLivePlugin ? nil : library.progress(for: series) }

    private var title: String {
        if series.source.isLivePlugin { return "观看直播" }
        guard let r = resume else { return "立即播放" }
        let safeEp = (series.episodeCount > 0 && r.episodeNumber > series.episodeCount) ? (r.episodeIndex + 1) : r.episodeNumber
        return series.source.isLongVideo && !multi ? "继续 " + Fmt.clock(Int(r.seconds)) : "继续第 \(safeEp) 集"
    }

    private var subLabel: String? {
        guard let r = resume, expand else { return nil }
        let pct = Int((r.fraction * 100).rounded())
        guard pct >= 3 && pct < 99 else { return nil }
        return "\(pct)%"
    }

    var body: some View {
        let frac = resume?.fraction ?? 0
        let useAccentFill = scheme == .light
        let bgFill: Color = useAccentFill ? STVTheme.accent : STVTheme.text
        let fgColor: Color = useAccentFill ? STVTheme.onAccent : STVTheme.bg
        let progTrack: Color = useAccentFill ? Color.white.opacity(0.24) : STVTheme.accent.opacity(0.24)
        let progFill: Color = scheme == .light ? YMTheme.lime : STVTheme.accent

        NavigationLink(value: Route.play(series, resume?.episodeIndex)) {
            let label = HStack(spacing: 8) {
                Image(systemName: "play.fill")
                    .font(.system(size: 13, weight: .bold))
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let sub = subLabel {
                    Text(sub)
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .opacity(0.76)
                }
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, 22)
            .frame(maxWidth: expand ? .infinity : nil)
            .frame(height: height)
            .overlay(alignment: .bottomLeading) {
                if frac > 0.02 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            progTrack
                            progFill
                                .frame(width: geo.size.width * min(1, max(0.06, frac)))
                        }
                    }
                    .frame(height: 3.5)
                    .allowsHitTesting(false)
                }
            }
            .clipShape(Capsule())
            .contentShape(Capsule())

            if visualTheme == .liquidGlass && floating {
                label
                    .liquidGlassCapsule(tone: .tinted(bgFill), interactive: true)
                    .shadow(color: useAccentFill ? bgFill.opacity(0.24) : STVTheme.barShadow, radius: 10, y: 4)
            } else {
                label
                    .background(Capsule().fill(bgFill))
                    .shadow(
                        color: useAccentFill ? bgFill.opacity(0.24) : STVTheme.barShadow,
                        radius: floating ? 12 : 7,
                        y: floating ? 5 : 3
                    )
            }
        }
        .buttonStyle(PressScale(scale: 0.97))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .accessibilityIdentifier(id ?? "detail.play")
    }
}

/// Coral-crimson favorite button placed directly beside the primary Play CTA.
private struct DetailHeart: View {
    let series: HGSeries
    var size: CGFloat = 50
    var floating: Bool = false
    var id = "detail.favorite"
    @ObservedObject private var library = LibraryStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let on = library.isFavorite(series)
        Button {
            DS.tick()
            withAnimation(DS.motion(DS.press, reduce: reduceMotion)) { library.toggleFavorite(series) }
        } label: {
            let icon = Image(systemName: on ? "heart.fill" : "heart")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(on ? STVTheme.favorite : STVTheme.text)
                .compatSymbolReplace()
                .frame(width: size, height: size)
                .contentShape(Circle())
            if on {
                icon.background {
                    Circle().fill(STVTheme.favoriteSoft)
                        .overlay(
                            Circle().strokeBorder(STVTheme.favoriteLine, lineWidth: 1.0)
                        )
                }
            } else {
                icon.ymControlSurface(Circle(), floating: floating)
            }
        }
        .buttonStyle(GlassPress())
        .accessibilityLabel(on ? "取消收藏" : "收藏")
        .accessibilityIdentifier(id)
    }
}

/// Inline 2-row preview grid anchored around the current resume episode.
private struct DetailInlineEpisodePreview: View {
    let series: HGSeries
    let episodes: [HGEpisode]
    let ascending: Bool
    let named: Bool
    let columns: Int
    @ObservedObject private var library = LibraryStore.shared

    var body: some View {
        let resume = library.progress(for: series)?.episodeIndex
        let range = EpisodeGroups.previewRange(total: episodes.count, columns: columns, rows: 2, resume: resume, ascending: ascending)
        if range.end >= range.start {
            EpisodeCells(
                series: series,
                episodes: episodes,
                range: range,
                ascending: ascending,
                named: named,
                columns: columns,
                resume: resume,
                onPick: nil
            )
        }
    }
}

/// Full group grid used inside the half-screen All-Episodes sheet (and any inline callers).
private struct DetailEpisodeGrid: View {
    let series: HGSeries
    let episodes: [HGEpisode]
    let range: EpisodeRange
    let ascending: Bool
    let named: Bool
    let columns: Int
    var onPick: ((Int) -> Void)? = nil
    @ObservedObject private var library = LibraryStore.shared

    var body: some View {
        EpisodeCells(
            series: series,
            episodes: episodes,
            range: range,
            ascending: ascending,
            named: named,
            columns: columns,
            resume: library.progress(for: series)?.episodeIndex,
            onPick: onPick
        )
    }
}

private struct EpisodeCells: View {
    let series: HGSeries
    let episodes: [HGEpisode]
    let range: EpisodeRange
    let ascending: Bool
    let named: Bool
    let columns: Int
    let resume: Int?
    let onPick: ((Int) -> Void)?

    var body: some View {
        let order = ascending ? Array(range.start...range.end) : Array((range.start...range.end).reversed())
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            ForEach(order, id: \.self) { i in
                if episodes.indices.contains(i) { cell(i, episodes[i]) }
            }
        }
    }

    @ViewBuilder private func cell(_ i: Int, _ e: HGEpisode) -> some View {
        let on = resume == i
        let watched = resume.map { i < $0 } ?? false
        let label = cellLabel(e, on: on, watched: watched)
        if let onPick {
            Button { onPick(i) } label: { label }
                .buttonStyle(PressScale(scale: 0.94))
                .accessibilityLabel(named && !e.title.isEmpty ? e.title : "第 \(e.ep) 集")
                .accessibilityValue(on ? "上次看到" : (watched ? "已看" : ""))
        } else {
            NavigationLink(value: Route.play(series, i)) { label }
                .buttonStyle(PressScale(scale: 0.94))
                .accessibilityLabel(named && !e.title.isEmpty ? e.title : "第 \(e.ep) 集")
                .accessibilityValue(on ? "上次看到" : (watched ? "已看" : ""))
        }
    }

    private func cellLabel(_ e: HGEpisode, on: Bool, watched: Bool) -> some View {
        Text(named && !e.title.isEmpty ? e.title : "\(e.ep)")
            .dsFont(named ? 12.5 : 15, on ? .bold : .semibold, relativeTo: .subheadline)
            .lineLimit(named ? 2 : 1)
            .minimumScaleFactor(0.8)
            .multilineTextAlignment(.center)
            .foregroundStyle(on ? STVTheme.accent : (watched ? STVTheme.secondary.opacity(0.75) : STVTheme.text))
            .padding(.horizontal, named ? 8 : 2)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                on ? STVTheme.accentSoft : (watched ? STVTheme.rail : STVTheme.glass),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(on ? STVTheme.accentLine : STVTheme.hairline, lineWidth: on ? 1.2 : 0.6)
            }
            .overlay(alignment: .bottom) {
                if on {
                    Capsule()
                        .fill(STVTheme.accent)
                        .frame(width: 12, height: 2.5)
                        .padding(.bottom, 4)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Poster shadow from a plain shape (the cover itself is never flattened for it).
private struct PosterLift: ViewModifier {
    let corner: CGFloat
    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(Color.black.shadow(.drop(color: .black.opacity(0.34), radius: 14, y: 10)))
                .padding(1)
        }
    }
}

/// Artwork grows with the pull-down instead of leaving a gap above it.
private struct StretchyTop: ViewModifier {
    let height: CGFloat
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.visualEffect { c, p in
                let pull = max(0, p.frame(in: .named("detail")).minY)
                return c.scaleEffect(1 + pull / height, anchor: .bottom)
            }
        } else {
            content
        }
    }
}

/// Simulator screenshot host for the related-seasons shelf (`STV_DETAIL_SHOT=1`).
/// Set `STV_LIVE_SERIES=<seriesId>` to load a real franchise instead of mock data.
struct DetailRelatedShotHost: View {
    @State private var series = HGSeries(
        seriesId: "7000001", title: "霸总的秘密助理",
        cover: "https://picsum.photos/seed/stv1/600/900", episodeCount: 12)
    @State private var seed: HGSeriesDetail?
    @State private var loading = true
    var body: some View {
        NavigationStack {
            Group {
                if let seed {
                    DramaDetailView(series: series, seededDetail: seed)
                        .id(seed.seriesId + "-\(seed.relatedSeries.count)")
                } else if loading {
                    DSLoading(tint: .white).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    DramaDetailView(series: series, seededDetail: .previewDetail)
                }
            }
        }
        .preferredColorScheme(.dark)
        .background(STVTheme.bg)
        .task {
            let live = ProcessInfo.processInfo.environment["STV_LIVE_SERIES"] ?? ""
            if HongguoClient.looksSID(live), let d = try? await HongguoClient.shared.detail(seriesId: live) {
                series = HGSeries(seriesId: d.seriesId, title: d.title, cover: d.cover, episodeCount: max(d.totalEps, d.episodes.count))
                seed = d
            } else {
                seed = .previewDetail
            }
            loading = false
        }
    }
}

/// One-shot live probe: franchise landing for a known multi-season stick_id.
struct ResolveProbeHost: View {
    @State private var lines: [String] = ["probing…"]
    private var vid: String {
        let e = ProcessInfo.processInfo.environment["STV_PROBE_VID"] ?? ""
        return e.isEmpty ? "7683440834066271256" : e
    }
    var body: some View {
        ScrollView { Text(lines.joined(separator: "\n")).font(.system(.footnote, design: .monospaced)).padding() }
            .task { await run() }
    }
    private func run() async {
        var out: [String] = []
        let d = HGPlayerDevice.current()
        out.append("player device src=\(d.source ?? "?") did=\(d.deviceId) (len=\(d.deviceId.count))")
        do {
            let r = try await HongguoClient.shared.resolve(vid: vid)
            out.append("OK streams=\(r.streams.count) err=\(r.err ?? "nil") duration=\(r.duration.map(String.init(describing:)) ?? "nil")")
            NSLog("[HG] probe resolve OK streams=%d", r.streams.count)
        } catch {
            out.append("FAIL \(error.localizedDescription)")
            NSLog("[HG] probe resolve FAIL %@", error.localizedDescription)
        }
        lines = out
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("resolve-probe.txt")
        try? out.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        NSLog("[HG] probe wrote %@", url.path)
    }
}

struct RelatedProbeHost: View {
    @State private var text = "probing…"
    var body: some View {
        ScrollView {
            Text(text).font(.system(.caption, design: .monospaced)).foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .background(Color.black)
        .task { await run() }
    }
    private func run() async {
        let sid = "7661844828728085528" // 被贬北凉… S1 from gateway tests
        var lines: [String] = ["stick_ids=" + sid]
        do {
            let items = try await HongguoClient.shared.seriesLanding(stickIds: sid)
            lines.append("landing count=\(items.count)")
            for s in items.prefix(20) {
                lines.append("\(s.seriesId) | \(s.title) | eps=\(s.episodeCount)")
            }
            let d = try await HongguoClient.shared.detail(seriesId: sid)
            lines.append("detail related=\(d.relatedSeries.count) title=\(d.title)")
            for s in d.relatedSeries.prefix(20) {
                lines.append("rel \(s.seriesId) | \(s.title)")
            }
        } catch {
            lines.append("ERR \(error)")
        }
        text = lines.joined(separator: "\n")
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("related-probe.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        lines.append("wrote \(url.path)")
        text = lines.joined(separator: "\n")
    }
}
