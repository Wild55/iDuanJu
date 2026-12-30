import SwiftUI

@main
struct STVApp: App {
    @UIApplicationDelegateAdaptor(OrientationGate.self) private var orientation
    @ObservedObject private var theme = AppThemeStore.shared
    @ObservedObject private var statusBar = StatusBarGate.shared
    @ObservedObject private var pipRestore = PiPRestoreCenter.shared
    init() {
        CFSolver.install()
        // Load plugin indexes & theme before anything reads `Sites.all`, `SourceGate`, or `STVTheme`.
        MainActor.assumeIsolated { _ = AppThemeStore.shared; _ = PluginStore.shared }
    }
    private var shotMode: Bool {
        ProcessInfo.processInfo.environment["STV_SHOTS"] == "1"
    }
    private var detailShot: Bool {
        ProcessInfo.processInfo.environment["STV_DETAIL_SHOT"] == "1"
    }
    private var probeRelated: Bool {
        ProcessInfo.processInfo.environment["STV_PROBE_RELATED"] == "1"
    }
    private var probeResolve: Bool {
        ProcessInfo.processInfo.environment["STV_PROBE_RESOLVE"] == "1"
    }
    /// Simulator smoke test: open the player straight on a hongguo series (`STV_PLAY_SERIES=<sid>`).
    private var playSeries: String { ProcessInfo.processInfo.environment["STV_PLAY_SERIES"] ?? "" }
    /// Simulator smoke test: open an actor page (`STV_ACTOR=<celebrity_id>`).
    private var actorShot: String { ProcessInfo.processInfo.environment["STV_ACTOR"] ?? "" }
    var body: some Scene {
        WindowGroup {
            StatusBarContainer(appearance: theme.appearance) {
                Group {
                    if let r = DebugRoute.current {
                        DebugRouteHost(route: r)
                    } else if !playSeries.isEmpty {
                        NavigationStack { VerticalPlayerView(series: HGSeries(seriesId: playSeries, title: "", cover: ""), startIndex: 0).routes() }
                    } else if !actorShot.isEmpty {
                        NavigationStack { ActorView(actor: HGCelebrity(id: actorShot, name: "", role: ProcessInfo.processInfo.environment["STV_ACTOR_ROLE"] ?? "")).routes() }
                    } else if probeResolve {
                        ResolveProbeHost()
                    } else if probeRelated {
                        RelatedProbeHost()
                    } else if detailShot {
                        DetailRelatedShotHost()
                    } else if shotMode {
                        PlayerChromeShotHost()
                    } else {
                        RootTabView()
                    }
                }
                .tint(STVTheme.accent)
                .environment(\.appVisualTheme, theme.visualTheme)
                .task {
                    await CFCookies.restoreFromWebKit()
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    await WebDAVSync.shared.autoSyncIfNeeded()
                    await PluginStore.shared.autoRefreshSubscriptionsIfNeeded()
                    #if DEBUG
                    // `STV_CF_SELFTEST=<url>`: run the silent solver against a public CF JS-challenge page and
                    // re-request it with URLSession (synced cookie + learned UA); results go to 站点诊断日志.
                    if let u = ProcessInfo.processInfo.environment["STV_CF_SELFTEST"], !u.isEmpty {
                        SiteUA.clear(.hanime1)
                        let before = try? await SiteHTTP.shared.raw(u, referer: nil, headers: ["User-Agent": DramaSource.hanime1.userAgent])
                        SiteLog.add("自测 前：HTTP \(before?.1 ?? -1) challenge=\(before.map { CFDetect.isChallenge(status: $0.1, headers: $0.2, body: $0.0) } ?? true)")
                        let ok = await CFSolver.shared.solve(.hanime1, u)
                        let after = try? await SiteHTTP.shared.raw(u, referer: nil, headers: ["User-Agent": DramaSource.hanime1.userAgent])
                        SiteLog.add("自测 后：solver=\(ok) HTTP \(after?.1 ?? -1) challenge=\(after.map { CFDetect.isChallenge(status: $0.1, headers: $0.2, body: $0.0) } ?? true) title=\(after.map { CFDetect.title($0.0) } ?? "-") cookies=\(CFCookies.names(for: u).joined(separator: ","))")
                        if !(after.map { !CFDetect.isChallenge(status: $0.1, headers: $0.2, body: $0.0) } ?? false) {
                            let viaWeb = await CFSolver.shared.fetch(.hanime1, u)
                            SiteLog.add("自测 WebView fetch：\(viaWeb.map { "len \($0.count) title=\(CFDetect.title($0)) challenge=\(CFDetect.isChallenge(status: 200, headers: [:], body: $0))" } ?? "nil")")
                        }
                    }
                    #endif
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    Task {
                        await PluginStore.shared.autoRefreshSubscriptionsIfNeeded()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    SourceGate.shared.relock()
                    Task {
                        await AppBackup.writeAutoBackupIfNeeded()
                        await WebDAVSync.shared.autoSyncIfNeeded()
                    }
                }
                .background(STVTheme.bg)
                // PiP restore from any page (user 2026-12-25): reopen
                // the player; close tap stays a close (didStop
                // teardown). 1.0.90: coordinator handed explicitly
                // via PiPRestoreCenter; completion(true) only after
                // this cover appears, else false after 1.5 s so the
                // system keeps the PiP window.
                .fullScreenCover(isPresented: Binding(
                    get: { pipRestore.pending != nil || pipRestore.presented != nil },
                    set: { if !$0 { pipRestore.pending = nil; pipRestore.presented = nil } }
                )) {
                    if let co = pipRestore.pending ?? pipRestore.presented {
                        // 1.0.91: reuse the PiP coordinator itself so
                        // restore continues the same item instantly
                        // instead of reloading (fresh coordinator spun).
                        // Single-owner: this cover only presents when
                        // teardownDeferredForPiP (old player page already
                        // left; detail has no inline player), so no second
                        // page holds the layer. onAppear reclaim clears
                        // retention after hand-off, pending holds co here.
                        NavigationStack {
                            VerticalPlayerView(series: co.series, startIndex: co.current ?? 0,
                                               existingCoordinator: co)
                        }
                        .background(Color.black)
                        .onAppear { pipRestore.coverAppeared(co) }
                        .onDisappear { co.logPiPSeek("pip restore onDisappear epoch=\(co.ownerEpoch) presentedSelf=\(pipRestore.presented === co)") }
                    } else {
                        Color.black
                    }
                }
            }
            .ignoresSafeArea()
            .persistentSystemOverlays(statusBar.homeIndicatorAutoHidden ? .hidden : .automatic)
        }
    }
}

/// Simulator screenshot hooks (`STV_ROUTE=...`), used to capture 设计图 for each screen.
enum DebugRoute {
    case root(Int), detail(String), search(String), searchEdit, actorRank, profile
    /// Multi-source hooks: `site:<source>:<id>`, `siteplay:<source>:<id>`, `board:<source>:<categoryId>`, `sources`, `licenses`.
    case site(DramaSource, String, play: Bool), board(DramaSource, String), sources, licenses, siteLog, plugins, history
    /// `fxplay:/abs/file.mp4` — player on a local test stream (UI tests for orientation / progress bar).
    case fixturePlay(String)
    /// `tgplay:<channel>/<msgId>/<mediaIndex>` — a public channel video (t.me/s) straight in the player.
    case tgPlay(String)
    #if DEBUG
    nonisolated(unsafe) private static var seededWatch = false
    #endif
    static var current: DebugRoute? {
        let env = ProcessInfo.processInfo.environment
        if let seed = env["STV_SEED_HISTORY"], !seed.isEmpty {
            MainActor.assumeIsolated { seed.split(separator: ",").reversed().forEach { LibraryStore.shared.addSearch(String($0)) } }
        }
        #if DEBUG
        // `STV_SEED_WATCH=N`: N fake 观看历史 records (UI tests for deleting records).
        if let n = env["STV_SEED_WATCH"].flatMap(Int.init), n > 0, !seededWatch {
            seededWatch = true   // `current` is re-read on every render: seed once, or deletions come back
            MainActor.assumeIsolated {
                for i in 0..<n {
             let s = HGSeries(seriesId: "seed\(i)", title: "测试记录 \(i + 1)", cover: "", episodeCount: 10)
             LibraryStore.shared.record(s, index: i % 10, ep: i % 10 + 1, seconds: Double(30 + i), duration: 120)
                }
            }
        }
        #endif
        guard let raw = env["STV_ROUTE"], !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "tab": return .root(Int(arg) ?? 0)
        case "detail": return .detail(arg)
        case "search": return .search(arg)
        case "searchedit": return .searchEdit
        case "actorrank": return .actorRank
        case "profile": return .profile
        #if DEBUG
        // Multi-source hooks are simulator-only: in Release they would bypass 片源管理 (hidden adult sources).
        case "sources": return .sources
        case "licenses": return .licenses
        case "history": return .history
        case "plugins": return .plugins
        case "sitelog": return .siteLog
        case "fxplay":
            // UI tests run in the simulator sandbox: #filePath points at the host checkout and is not readable.
            // The Debug-only build phase provides this clearly labelled local color-bar fixture, never Release.
            if !FileManager.default.fileExists(atPath: arg), arg.hasSuffix("player_landscape.mp4"),
               let local = Bundle.main.url(forResource: "ui_color_bars", withExtension: "mp4") {
                return .fixturePlay(local.path)
            }
            return .fixturePlay(arg)
        case "tgplay": return .tgPlay(arg)
        case "site", "siteplay", "board":
            let a = arg.split(separator: ":", maxSplits: 1).map(String.init)
            guard a.count == 2, let s = DramaSource(rawValue: a[0]) else { return nil }
            // `STV_STREAM=supjav-ST` pre-selects a 播放源 (same as tapping it on the detail page).
            if let want = env["STV_STREAM"], !want.isEmpty {
                MainActor.assumeIsolated { SitePrefs.preferredStream[s.rawValue + ":" + a[1]] = want }
            }
            return parts[0] == "board" ? .board(s, a[1]) : .site(s, a[1], play: parts[0] == "siteplay")
        #endif
        default: return nil
        }
    }
}

struct DebugRouteHost: View {
    let route: DebugRoute
    var body: some View {
        switch route {
        case .root: RootTabView()
        case .detail(let sid):
            #if DEBUG
            if ["ui-detail-sparse", "ui-detail-full", "ui-detail-lines"].contains(sid) {
                NativeDetailEvidence(sparse: sid.hasSuffix("sparse"), lines: sid.hasSuffix("lines"))
            } else { NavigationStack { DramaDetailView(series: HGSeries(seriesId: sid, title: "", cover: "")).routes() } }
            #else
            NavigationStack { DramaDetailView(series: HGSeries(seriesId: sid, title: "", cover: "")).routes() }
            #endif
        case .search(let q): NavigationStack { SearchView(initialQuery: q).routes() }
        case .searchEdit: NavigationStack { SearchView(startEditingHistory: true).routes() }
        case .actorRank: NavigationStack { ActorRankView().routes() }
        case .profile: NavigationStack { ProfileView().routes() }
        case .sources: NavigationStack { SourcesView().routes() }
        case .licenses: NavigationStack { LicensesView().routes() }
        case .history: NavigationStack { LibraryListView(kind: .history).routes() }
        case .plugins: NavigationStack { PluginsView().routes() }
        case .siteLog: NavigationStack { SiteLogView().routes() }
        case .fixturePlay(let path):
            NavigationStack {
                VerticalPlayerView(series: HGSeries(source: .telegram, seriesId: "fixture/1/0", title: ProcessInfo.processInfo.environment["STV_FX_TITLE"] ?? "本地彩条测试 · 非真实片源", cover: "",
                                                    duration: 60, onlineTime: 1_586_390_400, orientation: "landscape", page: URL(fileURLWithPath: path).absoluteString),
                                   startIndex: Int(ProcessInfo.processInfo.environment["STV_FX_START"] ?? "") ?? 0).routes()
            }
        case .tgPlay(let ref):
            NavigationStack { TGPlayRouteHost(ref: ref).routes() }
        case .site(let s, let id, let play):
            let series = HGSeries(source: s, seriesId: id, title: id.uppercased(), cover: "", orientation: "landscape")
            NavigationStack {
                Group { if play { VerticalPlayerView(series: series, startIndex: 0) } else { DramaDetailView(series: series) } }.routes()
            }
        case .board(let s, let c):
            NavigationStack {
                if let cat = Sites.provider(s)?.categories.first(where: { $0.id == c }) { BoardListView(board: BoardSpec(kind: .site(s, cat))).routes() }
            }
        }
    }
}

enum DebugScroll {
    /// `STV_SCROLL=0.5` → initial scroll anchor for screenshot of lower sections.
    static var anchor: UnitPoint {
        guard let v = Double(ProcessInfo.processInfo.environment["STV_SCROLL"] ?? "") else { return .top }
        return UnitPoint(x: 0.5, y: v)
    }
}

/// Loads one public post (t.me/s) and opens its video in the player — used to reproduce TG playback.
struct TGPlayRouteHost: View {
    let ref: String
    @State private var series: HGSeries?
    @State private var error = ""
    var body: some View {
        Group {
            if let series { VerticalPlayerView(series: series, startIndex: 0) }
            else { Text(error.isEmpty ? "加载帖子…" : error).foregroundStyle(.white) }
        }
        .task {
            let p = ref.split(separator: "/").map(String.init)
            guard p.count >= 2, let id = Int(p[1]) else { error = "bad ref"; return }
            let i = p.count > 2 ? Int(p[2]) ?? 0 : 0
            do {
                guard let post = try await TGClient.shared.post(p[0], id), let s = TGVideoProvider.series(post, media: i, channel: nil) else { error = "帖子无视频"; return }
                NSLog("%@", "[STV] tgplay \(ref) page=\(s.page?.prefix(60) ?? "-")")
                series = s
            } catch { self.error = error.localizedDescription }
        }
    }
}

#if DEBUG
/// Clearly labelled fixtures for verifying the native sparse-data detail layout, never used in Release.
private struct NativeDetailEvidence: View {
    let sparse: Bool
    /// Multi-line, multi-episode long-form title (TVBox / 采集站 shape).
    var lines = false
    private var seed: HGSeriesDetail {
        var d = HGSeriesDetail(seriesId: "ui-detail", title: "详情排版样例 · 非真实片源", cover: "",
            desc: String(repeating: "本地样例数据，仅验证排版、稀疏统计与滚动吸顶，不代表真实片源服务。", count: 4), author: "界面验证",
            actors: [], onlineTime: 0, totalEps: 48,
            episodes: (1...48).map { HGEpisode(ep: $0, vid: "fixture-\($0)", duration: 60, title: "测试第 \($0) 集") })
        d.favoriteCount = 403000; d.tags = ["本地样例", "排版验证"]
        if !sparse { d.rating = 8.6; d.ratingCount = "1.2万"; d.hotText = "512万" }
        d.relatedSeries = (1...3).map { HGSeries(seriesId: $0 == 1 ? "ui-detail" : "sample-\($0)", title: "本地系列样例 \($0)", cover: "", episodeCount: 48) }
        d.cast = (1...5).map { HGCelebrity(id: "sample-\($0)", name: "样例演员 \($0)", role: "饰 样例") }
        if !sparse { d.cover = "fixture://BC4749/p" }
        if lines {
            d.lines = ["主线", "高清", "备用"].enumerated().map { n, name in
                HGPlayLine(id: "l\(n)", name: name, episodes: (1...(48 - n * 6)).map { HGEpisode(ep: $0, vid: "fixture#\(n)#\($0)", duration: 0, title: n == 2 ? "第 \($0) 期 · 样例" : "第\($0)集") })
            }
            d.relatedSeries = []; d.cast = []
        }
        return d
    }
    private var series: HGSeries {
        lines ? HGSeries(source: .telegram, seriesId: "ui-detail", title: seed.title, cover: seed.cover, episodeCount: 48, orientation: "portrait")
            : HGSeries(seriesId: "ui-detail", title: seed.title, cover: seed.cover, episodeCount: 48)
    }
    var body: some View {
        NavigationStack { DramaDetailView(series: series, seededDetail: seed).routes() }
    }
}
#endif
