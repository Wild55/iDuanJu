import SwiftUI

struct ProfileView: View {
    @State private var message: String?
    @State private var loginPluginID: String?
    @State private var backupBusy: String?
    @State private var refreshTick = 0
    @State private var showUpdateMirror = false
    @State private var showReleaseList = false

    @ObservedObject private var webdav = WebDAVSync.shared
    @ObservedObject private var theme = AppThemeStore.shared
    @ObservedObject private var updater = AppUpdater.shared
    @Environment(\.layoutMetrics) private var layout

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text("我的").dsFont(32, .heavy, relativeTo: .largeTitle).foregroundStyle(STVTheme.text)
                            .accessibilityAddTraits(.isHeader)
                        YMDoodleSparkle()
                            .fill(STVTheme.accent)
                            .frame(width: 15, height: 15)
                            .rotationEffect(.degrees(12))
                    }
                    YMAnimatedWave(waves: 3, color: STVTheme.accent.opacity(0.75), lineWidth: 2.2, speed: 1.8, active: false)
                        .frame(width: 62, height: 8)
                }
                .padding(.horizontal, layout.tier == .compact ? 20 : layout.pagePadding)

                if layout.tier == .expanded {
                    HStack(alignment: .top, spacing: 20) {
                        VStack(alignment: .leading, spacing: 22) {
                            PluginAccountsSection(message: $message, loginPluginID: $loginPluginID)
                            ProfileLibrary()
                            ProfileLinks(refreshTick: refreshTick)
                            versionFooter
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .leading, spacing: 22) {
                            ProfileAppearanceSection()
                            updateSection
                            backupAndMaintenance
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: 1240)
                    .frame(maxWidth: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 24) {
                        PluginAccountsSection(message: $message, loginPluginID: $loginPluginID)
                        ProfileLibrary()
                        ProfileAppearanceSection()
                        ProfileLinks(refreshTick: refreshTick)
                        updateSection
                        backupAndMaintenance
                        versionFooter
                    }
                    .frame(maxWidth: layout.tier == .medium ? 740 : .infinity)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.top, 8).padding(.bottom, 24)
            .compatScrollContent()
        }
        .scrollIndicators(.hidden)
        .dsStatusFade()
        .dsAmbient(cool: true)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(item: Binding(get: { loginPluginID.map(LoginTarget.init) }, set: { loginPluginID = $0?.id })) { t in
            PluginLoginSheet(pluginID: t.id) {
                if let p = PluginAccountManager.shared.profile(for: t.id) {
                    message = "已登录：\(p.nickname)"
                }
                if PluginStore.snapshot(t.id)?.manifest.type == .music {
                    Task { _ = await MusicStore.shared.syncCloudPlaylists() }
                }
            }
        }
        .sheet(isPresented: $showUpdateMirror) {
            AppUpdateMirrorSheet(updater: updater) { toast in
                message = toast
            }
        }
        .sheet(isPresented: $showReleaseList) {
            AppReleaseListSheet(updater: updater)
        }
        .dsToast($message, icon: "checkmark.circle.fill", bottom: 16)
    }

    private struct LoginTarget: Identifiable { let id: String }

    @ViewBuilder private var updateSection: some View {
        DSSection("版本列表", separatorInset: 58) {
            DSRow(
                "iOS 版本列表",
                icon: "clock.arrow.circlepath",
                subtitle: "查看全部 iOS 历史版本，可按需手动下载 IPA 升级或回退",
                value: updater.currentVersionString,
                chevron: true
            ) {
                showReleaseList = true
            }
            DSRow(
                "下载加速镜像",
                icon: "network",
                subtitle: "国内网络可配置 GitHub 加速前缀",
                value: updater.mirrorLabel,
                chevron: true
            ) {
                showUpdateMirror = true
            }
        }
    }

    @ViewBuilder private var backupAndMaintenance: some View {
        DSSection(
            "数据备份与迁移",
            footer: "支持 WebDAV 多端同步进度与插件；换证书自签或换机前也可导出本地备份，退到后台会自动写入系统「文件 → 我的 iPhone → i短剧 → AutoBackup」防掉签。",
            separatorInset: 58
        ) {
            DSLinkRow("WebDAV 多端同步", route: Route.webdav, icon: "icloud.and.arrow.up", value: webdav.statusBadge)
            DSRow(
                backupBusy == "export" ? "正在打包备份…" : "导出全量备份",
                icon: "square.and.arrow.up",
                subtitle: "插件、片源、观看历史、收藏、书源与小说"
            ) { Task { await exportBackup() } }
            DSRow(
                backupBusy == "import" ? "正在恢复备份…" : "从备份文件恢复",
                icon: "arrow.down.doc",
                subtitle: "导入 .idjbackup 无损合并恢复"
            ) { Task { await importBackup() } }
        }
        DSSection("维护", separatorInset: 58) {
            maintenance("重启插件运行时", "arrow.counterclockwise") {
                PluginRuntime.unloadAll()
                message = "已重载所有插件运行时"
            }
            maintenance("清空封面缓存", "photo.stack") { await CoverStore.shared.clear(); message = "封面缓存已清空" }
            maintenance("清空播放缓存", "trash") {
                await Task.detached { try? FileManager.default.removeItem(at: EpisodePlaybackLoader.cacheDir) }.value
                message = "播放缓存已清空"
            }
        }
    }

    private var versionFooter: some View {
        Text("所有数据由本机直连上游，观看记录和收藏只保存在本机。\n\(Self.versionText)")
            .dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.tertiary).lineSpacing(3).padding(.horizontal, 20)
    }

    static var versionText: String {
        let i = Bundle.main.infoDictionary
        return "i短剧 \(i?["CFBundleShortVersionString"] as? String ?? "") (\(i?["CFBundleVersion"] as? String ?? ""))"
    }

    private func maintenance(_ t: String, _ icon: String, _ action: @escaping () async -> Void) -> some View {
        DSRow(t, icon: icon) { Task { await action() } }
    }

    private func exportBackup() async {
        guard backupBusy == nil else { return }
        backupBusy = "export"
        defer { backupBusy = nil }
        do {
            let url = try await AppBackup.exportTemporaryFile()
            await SystemFilePicker.shareFile(url)
        } catch {
            message = "备份失败：\(error.localizedDescription)"
        }
    }

    private func importBackup() async {
        guard backupBusy == nil else { return }
        let urls = await SystemFilePicker.pick(types: [.data, .json, .item])
        guard let url = urls.first else { return }
        backupBusy = "import"
        defer { backupBusy = nil }
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try SystemFilePicker.readAndClean(url, maxBytes: 128 << 20)
            }.value
            let summary = try await AppBackup.restore(from: loaded.data)
            refreshTick += 1
            message = summary.toastText
        } catch CocoaError.fileReadTooLarge {
            message = "备份文件过大（超过 128 MB）"
        } catch {
            message = error.localizedDescription
        }
    }
}

// Every block observes only what it shows: playback progress, plugin installs or a profile refresh re-render one block.

private struct PluginAccountsSection: View {
    @Binding var message: String?
    @Binding var loginPluginID: String?
    @State private var showAllSheet = false
    @ObservedObject private var store = PluginStore.shared
    @ObservedObject private var accounts = PluginAccountManager.shared

    /// Music plugin logins belong in the Music module's own account settings, not on the main Profile header.
    private var loginPlugins: [InstalledPlugin] {
        store.visiblePlugins.filter { $0.enabled && $0.manifest.allowsLogin && $0.manifest.type != .music }
    }

    var body: some View {
        if loginPlugins.count == 1, let plugin = loginPlugins.first {
            accountCard(plugin)
                .padding(.horizontal, 16)
        } else if loginPlugins.count > 1 {
            let loggedCount = loginPlugins.filter { accounts.profile(for: $0.id) != nil }.count
            Button { showAllSheet = true } label: {
                HStack(spacing: 12) {
                    IconWell(systemName: "person.2.circle", size: 46)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("片源插件账号").dsFont(16, .semibold, relativeTo: .headline).foregroundStyle(STVTheme.text)
                        Text(loggedCount > 0 ? "已登录 \(loggedCount)/\(loginPlugins.count) 个，点此管理与同步" : "可登录 \(loginPlugins.count) 个片源插件账号，同步观看进度与收藏")
                            .dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(STVTheme.tertiary)
                }
                .padding(14)
                .dsCard(20)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .sheet(isPresented: $showAllSheet) {
                NavigationStack {
                    ScrollView {
                        VStack(spacing: 12) {
                            ForEach(loginPlugins) { plugin in
                                accountCard(plugin)
                            }
                        }
                        .padding(16)
                    }
                    .background(STVTheme.bg)
                    .navigationTitle("片源插件账号")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { Button("完成") { showAllSheet = false } }
                    }
                }
            }
        }
    }

    private func accountCard(_ plugin: InstalledPlugin) -> some View {
        let pid = plugin.id
        let prof = accounts.profile(for: pid)
        return HStack(spacing: 12) {
            if let prof {
                if !prof.avatarUrl.isEmpty {
                    CoverView(url: prof.avatarUrl, corner: 24, maxPixelSize: CoverPixels.thumb).frame(width: 48, height: 48)
                } else {
                    Circle().fill(STVTheme.accentSoft).frame(width: 48, height: 48)
                        .overlay(Text(String(prof.nickname.prefix(1))).font(.headline).foregroundStyle(STVTheme.accent))
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(prof.nickname).dsFont(17, .semibold, relativeTo: .headline).foregroundStyle(STVTheme.text).lineLimit(1)
                        DSTag(text: plugin.manifest.name)
                    }
                    Text(accounts.lastSyncNote[pid] ?? (prof.subtitle.isEmpty ? "已连接，观看进度与收藏自动同步" : prof.subtitle))
                        .dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    Task {
                        await accounts.syncAccount(pid, force: true)
                        message = accounts.lastSyncNote[pid] ?? "同步完成"
                    }
                } label: {
                    MiniButtonLabel(title: accounts.syncing.contains(pid) ? "同步中" : "同步", tint: STVTheme.accent, ground: STVTheme.accentSoft)
                }
                .buttonStyle(PressScale())
                Button {
                    Task {
                        await accounts.logout(pid)
                        message = "已退出 \(plugin.manifest.name) 账号"
                    }
                } label: { MiniButtonLabel(title: "退出", tint: STVTheme.secondary, ground: STVTheme.glass) }
                .buttonStyle(PressScale())
            } else {
                IconWell(systemName: accounts.supportsQrLogin(pid) ? "qrcode.viewfinder" : "person.crop.circle", size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(plugin.manifest.name) 登录").dsFont(17, .semibold, relativeTo: .headline).foregroundStyle(STVTheme.text).lineLimit(1)
                    Text(accounts.supportsQrLogin(pid) ? "扫码连接账号，同步观看进度与收藏" : "登录插件账号，同步云端记录")
                        .dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    showAllSheet = false
                    loginPluginID = pid
                } label: {
                    PillButtonLabel(title: accounts.supportsQrLogin(pid) ? "去扫码" : "去登录", small: true)
                }
                .buttonStyle(PressScale())
            }
        }
        .padding(14)
        .dsCard(20)
        .task(id: pid) {
            if accounts.isLoggedIn(pid) { _ = await accounts.refreshProfile(pid, pullAfter: false) }
        }
    }
}

private struct ProfileLibrary: View {
    @ObservedObject private var library = LibraryStore.shared
    var body: some View {
        let watching = Array(library.continueWatching.prefix(10)), favorites = library.favorites
        if !watching.isEmpty { ContinueRow(items: watching) }
        DSSection(separatorInset: 58) {
            DSLinkRow("观看历史", route: Route.history, icon: "clock.arrow.circlepath", value: watching.isEmpty ? nil : "\(library.continueWatching.count)")
            DSLinkRow("剧星榜", route: Route.actorRank, icon: "star.circle")
            DSLinkRow("我的收藏", route: Route.favorites, icon: "heart", value: "\(favorites.count)")
        }
    }
}

private struct ProfileAppearanceSection: View {
    @ObservedObject private var theme = AppThemeStore.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("外观与主题")
                .dsFont(13, .semibold, relativeTo: .footnote)
                .foregroundStyle(STVTheme.secondary)
                .padding(.horizontal, 20)

            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    ForEach(AppVisualTheme.allCases) { option in
                        themeTile(option)
                    }
                }

                SegmentedTabs(
                    items: AppAppearanceMode.allCases,
                    selection: $theme.appearance,
                    label: \.title,
                    idPrefix: "profile.appearance"
                )
            }
            .padding(14)
            .dsCard(20)
            .padding(.horizontal, 16)
        }
    }

    private func themeTile(_ option: AppVisualTheme) -> some View {
        let on = theme.visualTheme == option
        let isGlass = option == .liquidGlass
        let previewAccent: Color = STVTheme.accent
        let previewBg: Color = scheme == .dark
            ? Color(red: 0.08, green: 0.08, blue: 0.095)
            : Color(red: 0.965, green: 0.955, blue: 0.925)

        return Button {
            guard !on else { return }
            DS.tick()
            withAnimation(DS.motion(DS.select, reduce: reduceMotion)) {
                theme.visualTheme = option
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(previewBg)
                        .frame(height: 52)
                        .overlay(alignment: .topTrailing) {
                            Circle()
                                .fill(previewAccent.opacity(isGlass ? 0.30 : 0.20))
                                .frame(width: 34, height: 34)
                                .blur(radius: 8)
                                .offset(x: 6, y: -6)
                        }
                        .overlay {
                            if isGlass {
                                HStack(spacing: 6) {
                                    Capsule()
                                        .fill(
                                            LinearGradient(
                                                colors: scheme == .dark
                                                    ? [Color.white.opacity(0.24), Color.white.opacity(0.08)]
                                                    : [Color.white.opacity(0.88), Color.white.opacity(0.45)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .overlay(Capsule().strokeBorder(Color.white.opacity(scheme == .dark ? 0.36 : 0.80), lineWidth: 0.9))
                                        .frame(width: 44, height: 18)
                                    YMDoodleSparkle()
                                        .fill(previewAccent)
                                        .frame(width: 14, height: 14)
                                }
                                .padding(.horizontal, 10)
                            } else {
                                HStack(spacing: 6) {
                                    Capsule()
                                        .fill(scheme == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.92))
                                        .overlay(
                                            Capsule().strokeBorder(
                                                scheme == .dark ? Color.white.opacity(0.28) : Color.black.opacity(0.20),
                                                style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [4, 3])
                                            )
                                        )
                                        .frame(width: 44, height: 18)
                                    YMDoodleSparkle()
                                        .fill(previewAccent)
                                        .frame(width: 14, height: 14)
                                }
                                .padding(.horizontal, 10)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }

                HStack(spacing: 4) {
                    Text(option.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(on ? STVTheme.accent : STVTheme.text)
                    Spacer(minLength: 0)
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(on ? STVTheme.accent : STVTheme.tertiary)
                }

                Text(option.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(STVTheme.secondary)
                    .lineLimit(1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(on ? STVTheme.accentSoft : STVTheme.glass)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(on ? STVTheme.accentLine : STVTheme.hairline, lineWidth: on ? 1.4 : 0.8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(PressScale(scale: 0.97))
        .accessibilityIdentifier("profile.theme.\(option.rawValue)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct ProfileLinks: View {
    var refreshTick: Int = 0
    @ObservedObject private var gate = SourceGate.shared
    /// Counts of stores that load from disk: read after the first frame instead of while 我的 is being built.
    @State private var counts = Counts()
    private struct Counts: Equatable { var channels: String?; var manga: String?; var music: String?; var downloads: String?; var plugins: String? }

    var body: some View {
        Group {
            DSSection(separatorInset: 58) {
                DSLinkRow("Telegram 频道", route: Route.channels, icon: "paperplane", value: counts.channels)
                DSLinkRow("漫画", route: Route.mangaHome, icon: "book", value: counts.manga)
                DSLinkRow("音乐与音源设置", route: Route.musicSettings, icon: "music.note.list", value: counts.music)
                DSLinkRow("下载管理", route: Route.downloads, icon: "arrow.down.circle", value: counts.downloads)
            }
            DSSection(separatorInset: 58) {
                DSLinkRow("片源管理", route: Route.sources, icon: "square.stack.3d.down.right", value: counts.plugins ?? "插件驱动")
                DSLinkRow("插件", route: Route.plugins, icon: "puzzlepiece.extension", value: counts.plugins)
                DSLinkRow("内容过滤词表", route: Route.contentFilter, icon: "line.3.horizontal.decrease.circle", value: ContentFilterStore.shared.isDefault ? nil : "已自定义")
                DSLinkRow("开源许可", route: Route.licenses, icon: "doc.text")
            }
        }
        .task(id: refreshTick) {
            await Task.yield()
            let plugins = PluginStore.shared.visiblePlugins.count
            let loggedInCount = MusicStore.shared.sourcePrefs.filter { $0.customCookie?.isEmpty == false }.count
            let musicSrc = MusicStore.shared.enabledOnlineSources.count + MusicStore.shared.nasConfigs.count
            counts = Counts(channels: "\(TGStore.shared.visibleChannels.count) 个",
                            manga: MangaStore.shared.favorites.isEmpty ? nil : "收藏 \(MangaStore.shared.favorites.count)",
                            music: loggedInCount > 0 ? "已登录 \(loggedInCount) · \(musicSrc) 源" : "\(musicSrc) 源",
                            downloads: TGDownloads.shared.visible.isEmpty ? nil : "\(TGDownloads.shared.visible.count)",
                            plugins: plugins > 0 ? "\(plugins) 个" : nil)
        }
    }
}
