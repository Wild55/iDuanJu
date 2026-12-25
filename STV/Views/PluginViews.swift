import SwiftUI
import UniformTypeIdentifiers
import CoreImage.CIFilterBuiltins

extension PluginType {
    static let workbenchOrder: [PluginType] = [.shortdrama, .novel, .comic, .music, .video, .live]

    var iconName: String {
        switch self {
        case .shortdrama: "film.stack"
        case .video: "play.rectangle.fill"
        case .novel: "book.closed.fill"
        case .comic: "square.grid.2x2.fill"
        case .music: "music.note"
        case .live: "dot.radiowaves.left.and.right"
        }
    }

    var tintColor: Color {
        switch self {
        case .shortdrama: STVTheme.accent
        case .video: Color(red: 0.35, green: 0.56, blue: 0.96)
        case .novel: STVTheme.accentWarm
        case .comic: Color(red: 0.88, green: 0.42, blue: 0.55)
        case .music: STVTheme.ok
        case .live: Color(red: 0.62, green: 0.48, blue: 0.95)
        }
    }

    var softColor: Color {
        switch self {
        case .shortdrama: STVTheme.accentSoft
        case .video: Color(red: 0.35, green: 0.56, blue: 0.96).opacity(0.14)
        case .novel: STVTheme.warmSoft
        case .comic: Color(red: 0.88, green: 0.42, blue: 0.55).opacity(0.14)
        case .music: STVTheme.okSoft
        case .live: Color(red: 0.62, green: 0.48, blue: 0.95).opacity(0.14)
        }
    }
}

func resolvedSubManifestURL(_ manifest: String, base subURL: String?) -> String {
    guard let subURL, let base = URL(string: subURL), let abs = URL(string: manifest, relativeTo: base)?.absoluteString else { return manifest }
    return abs
}

func shortPluginOrigin(_ raw: String, subscriptions: [PluginSubscription]) -> String {
    if raw.hasPrefix("订阅：") {
        let u = String(raw.dropFirst(3))
        if let sub = subscriptions.first(where: { $0.url == u }), !sub.name.isEmpty { return sub.name }
        if let host = URL(string: u)?.host, !host.isEmpty { return host }
        return "订阅源"
    }
    if raw.hasPrefix("文件：") { return "本地文件" }
    if raw.hasPrefix("内置：") { return "内置" }
    if raw.hasPrefix("local-plugins/") { return "本地导入" }
    if let host = URL(string: raw)?.host, !host.isEmpty { return host }
    return raw.isEmpty ? "本地" : raw
}

/// 我的 → 插件：方案 B 频道折叠工作台（健康总览 + 6 大内容频道虚拟化折叠抽屉 + 批量治理 + 两层订阅中心）。
struct PluginsView: View {
    private enum Mode: String, Hashable {
        case channels, subs
    }
    private enum StatusFilter: String, CaseIterable {
        case all = "全部", on = "已启用", off = "已停用", updatable = "可更新", error = "异常", login = "需登录", adult = "18+"
    }
    private enum SubFilter: String, CaseIterable {
        case all = "全部", updates = "有更新", failed = "拉取失败"
    }

    @ObservedObject private var store = PluginStore.shared
    @ObservedObject private var gate = SourceGate.shared
    @ObservedObject private var accounts = PluginAccountManager.shared

    @State private var mode: Mode = .channels
    @State private var query = ""
    @State private var statusFilter: StatusFilter = .all
    @State private var expandedTypes: Set<PluginType> = []
    @State private var didInitExpanded = false

    @State private var batchMode = false
    @State private var selectedIDs: Set<String> = []
    @State private var confirmBatchUninstall = false
    @State private var activePluginID: String?
    @State private var activeSubURL: String?

    @State private var subQuery = ""
    @State private var subFilter: SubFilter = .all

    @State private var pending: PendingInstall?
    @State private var batch: BatchInstall?
    @State private var updates: [PendingInstall] = []
    @State private var busy: String?
    @State private var message: String?
    @State private var showURL = false
    @State private var urlText = ""
    @State private var showPaste = false
    @State private var showSub = false
    @State private var subText = ""
    @State private var bundled: [(name: String, manifest: PluginManifest, data: Data)] = []

    private var availableModes: [Mode] { [.channels, .subs] }

    private var hiddenAdult: Int { store.plugins.count - store.visiblePlugins.count }

    /// Subscriptions already fetched may declare newer versions for installed plugins.
    private var subscriptionUpdates: [String: (version: String, url: String, subURL: String)] {
        var map: [String: (String, String, String)] = [:]
        for sub in store.subscriptions {
            for e in sub.plugins {
                guard let ver = e.version, let inst = store.plugin(e.id),
                      PluginManifest.compare(ver, inst.manifest.version) > 0 else { continue }
                if let prev = map[e.id], PluginManifest.compare(prev.0, ver) >= 0 { continue }
                map[e.id] = (ver, resolvedSubManifestURL(e.manifest, base: sub.url), sub.url)
            }
        }
        return map
    }

    private var updatableIDs: Set<String> {
        Set(updates.map(\.manifest.id)).union(subscriptionUpdates.keys)
    }

    private func isErrorPlugin(_ p: InstalledPlugin) -> Bool {
        p.disabledReason != nil || p.failures > 0
    }

    private var filteredPlugins: [InstalledPlugin] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let updIDs = updatableIDs
        return store.visiblePlugins.filter { p in
            switch statusFilter {
            case .all: break
            case .on: if !p.enabled { return false }
            case .off: if p.enabled { return false }
            case .updatable: if !updIDs.contains(p.id) { return false }
            case .error: if !isErrorPlugin(p) { return false }
            case .login: if !p.manifest.allowsLogin { return false }
            case .adult: if !p.manifest.adult { return false }
            }
            guard !q.isEmpty else { return true }
            let origin = shortPluginOrigin(p.origin, subscriptions: store.subscriptions)
            return p.manifest.name.localizedCaseInsensitiveContains(q)
                || p.id.localizedCaseInsensitiveContains(q)
                || p.manifest.author.name.localizedCaseInsensitiveContains(q)
                || (p.manifest.description ?? "").localizedCaseInsensitiveContains(q)
                || origin.localizedCaseInsensitiveContains(q)
                || p.manifest.httpDomains.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    private var filteredSubscriptions: [PluginSubscription] {
        let q = subQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.subscriptions.filter { s in
            switch subFilter {
            case .all: break
            case .updates: if subUpdatableCount(s) == 0 { return false }
            case .failed: if s.error == nil { return false }
            }
            guard !q.isEmpty else { return true }
            return s.name.localizedCaseInsensitiveContains(q) || s.url.localizedCaseInsensitiveContains(q)
        }
    }

    private func subVisibleEntries(_ s: PluginSubscription) -> [PluginSubscription.Entry] {
        s.plugins.filter { !($0.adult ?? true) || gate.unlocked }
    }

    private func subUpdatableCount(_ s: PluginSubscription) -> Int {
        subVisibleEntries(s).filter { e in
            guard let inst = store.plugin(e.id), let ver = e.version else { return false }
            return PluginManifest.compare(ver, inst.manifest.version) > 0
        }.count
    }

    private func subInstalledCount(_ s: PluginSubscription) -> Int {
        subVisibleEntries(s).filter { store.plugin($0.id) != nil }.count
    }

    var body: some View {
        let allVisible = store.visiblePlugins
        let filtered = filteredPlugins
        let updIDs = updatableIDs
        let grouped = Dictionary(grouping: filtered, by: { $0.manifest.type })
        let activeTypes = PluginType.workbenchOrder.filter { !(grouped[$0] ?? []).isEmpty }
        let autoExpand = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || statusFilter != .all

        List {
            // Top workspace header: Health Overview + Mode Switcher + Message Banner
            Group {
                healthStrip(allVisible: allVisible, updatableCount: updIDs.count)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                if availableModes.count > 1 {
                    SegmentedTabs(items: availableModes, selection: $mode, label: { modeTitle($0) })
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                }
                if let message {
                    banner(message).padding(.top, 12)
                }
            }
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)

            switch mode {
            case .channels:
                channelsModeContent(
                    allVisible: allVisible,
                    filtered: filtered,
                    grouped: grouped,
                    activeTypes: activeTypes,
                    autoExpand: autoExpand,
                    updIDs: updIDs
                )
            case .subs:
                subscriptionsModeContent()
            }

            // Footer note
            Group {
                if hiddenAdult > 0 && mode == .channels {
                    note("另有 \(hiddenAdult) 个成人插件已隐藏：在「片源管理」解锁后显示。").padding(.top, 12)
                }
                note("插件在独立沙箱里运行：无 eval、严控域名白名单与私网隔离，Cookie 与存储互不可见。")
                    .padding(.top, 10)
                    .padding(.bottom, batchMode ? 110 : 36)
            }
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .overlay(alignment: .bottom) { batchActionBar(filtered) }
        .navigationDestination(isPresented: Binding(get: { activePluginID != nil }, set: { if !$0 { activePluginID = nil } })) {
            if let id = activePluginID { PluginDetailView(id: id).toolbar(.hidden, for: .tabBar) }
        }
        .navigationDestination(isPresented: Binding(get: { activeSubURL != nil }, set: { if !$0 { activeSubURL = nil } })) {
            if let url = activeSubURL { PluginSubscriptionDetailView(subURL: url).toolbar(.hidden, for: .tabBar) }
        }
        .dsNavigation(batchMode ? "已选 \(selectedIDs.count) 项" : "插件") { navTrailing(allVisible: allVisible, updatableCount: updIDs.count) }
        .dsToast($message)
        .overlay { if busy == "prepare" { DSBusyOverlay(label: "正在准备插件…") } }
        .animation(DS.panel, value: busy)
        .animation(DS.panel, value: batchMode)
        .dsConfirm(
            "卸载所选的 \(selectedIDs.count) 个插件？",
            isPresented: $confirmBatchUninstall,
            message: "将同时清理它们的独立 Cookie 与私有存储，可在订阅源中重新安装。",
            confirm: "卸载"
        ) {
            let ids = selectedIDs
            store.uninstallBatch(ids)
            selectedIDs.removeAll()
            batchMode = false
            message = "已批量卸载 \(ids.count) 个插件"
        }
        .sheet(item: $pending) { p in
            PluginConsentSheet(pending: p) { ok in
                pending = nil
                guard ok else { return }
                do {
                    try store.commit(p)
                    updates.removeAll { $0.manifest.id == p.manifest.id }
                    message = "已安装 \(p.manifest.name) \(p.manifest.version)"
                } catch { message = error.localizedDescription }
            }
        }
        .sheet(item: $batch) { b in
            VStack(spacing: 0) {
                Button("继续添加（换文件夹再选）") {
                    let acc = b
                    batch = nil
                    Task {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        await pickPluginFile(accumulating: acc)
                    }
                }
                .padding(.top, 14)
                PluginBatchConsentSheet(batch: b) { ok in
                batch = nil
                guard ok else { return }
                var installed = 0
                var failures = b.failed
                for p in b.items {
                    do { try store.commit(p); installed += 1 }
                    catch { failures.append("\(p.manifest.name)：\(error.localizedDescription)") }
                }
                message = "已安装 \(installed) 个插件" + (failures.isEmpty ? "" : "；跳过 \(failures.count) 个：\(failures.joined(separator: "；"))")
                }
            }
        }
        .dsDialog("插件或订阅网址", isPresented: $showURL, message: "支持 .idjplugin、manifest.json、订阅链接与 M3U 频道列表") {
            [.cancel(), .primary("下一步", disabled: { urlText.trimmingCharacters(in: .whitespaces).isEmpty }) { interpret(urlText) }]
        } extra: {
            DSTextField("https://…/subscription.json 或 .idjplugin", text: $urlText, icon: "link").textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
        }
        .dsDialog("添加订阅地址", isPresented: $showSub) {
            [.cancel(), .primary("添加", disabled: { subText.trimmingCharacters(in: .whitespaces).isEmpty }) {
                Task { do { try await store.addSubscription(subText); message = "已添加订阅源" } catch { message = error.localizedDescription } }
            }]
        } extra: {
            DSTextField("https://…/subscription.json", text: $subText, icon: "link").textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
        }
        .sheet(isPresented: $showPaste) { PasteSheet { text in showPaste = false; if let text { interpret(text) } } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plugins.root")
        .task {
            initDefaultExpansionIfNeeded()
            if bundled.isEmpty { bundled = await Task.detached { PluginInstaller.bundled() }.value }
        }
        .compatOnChange(of: mode) { next in
            if next != .channels && batchMode {
                batchMode = false
                selectedIDs.removeAll()
            }
        }
        #if DEBUG
        .task { if ProcessInfo.processInfo.environment["STV_PLUGIN_CONSENT_DEMO"] == "1", pending == nil { pending = DebugPlugins.demoPending(update: true) } }
        #endif
    }

    private func initDefaultExpansionIfNeeded() {
        guard !didInitExpanded else { return }
        didInitExpanded = true
        let all = store.visiblePlugins
        if all.count <= 15 {
            expandedTypes = Set(all.map(\.manifest.type))
        } else {
            let grouped = Dictionary(grouping: all, by: { $0.manifest.type })
            expandedTypes = Set(grouped.compactMap { type, list in list.count <= 8 ? type : nil })
        }
    }

    private func modeTitle(_ m: Mode) -> String {
        switch m {
        case .channels: return "频道工作台"
        case .subs: return "订阅 (\(store.subscriptions.count))"
        }
    }

    // MARK: - Nav Trailing Toolbar

    @ViewBuilder private func navTrailing(allVisible: [InstalledPlugin], updatableCount: Int) -> some View {
        HStack(spacing: 6) {
            if mode == .channels && !allVisible.isEmpty {
                Button {
                    DS.tick()
                    withAnimation(DS.select) {
                        batchMode.toggle()
                        if !batchMode { selectedIDs.removeAll() }
                    }
                } label: {
                    Text(batchMode ? "完成" : "批量")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(batchMode ? STVTheme.accent : STVTheme.text)
                        .padding(.horizontal, 11).frame(height: 36)
                        .background(Capsule().fill(batchMode ? STVTheme.accentSoft : STVTheme.glass))
                }
                .buttonStyle(PressScale())
                .accessibilityIdentifier("plugins.batch.toggle")
            }

            if !batchMode {
                Button { Task { await checkUpdates() } } label: {
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if busy == "update" || busy == "subs" {
                                DSSpinner(size: 15)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(STVTheme.text)
                            }
                        }
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(STVTheme.glass))
                        if updatableCount > 0 && busy == nil {
                            Circle().fill(STVTheme.accent)
                                .frame(width: 8, height: 8)
                                .offset(x: -4, y: 4)
                        }
                    }
                }
                .buttonStyle(PressScale())
                .disabled(busy != nil)
                .accessibilityLabel("检查更新")
                .accessibilityIdentifier("plugins.update")

                Menu {
                    Button { urlText = ""; showURL = true } label: {
                        Label("从网址 / 订阅添加", systemImage: "link")
                    }
                    .accessibilityIdentifier("plugins.add.url")
                    Button { Task { try? await Task.sleep(nanoseconds: 400_000_000); await pickPluginFile() } } label: {
                        Label("导入文件 (.idjplugin / .m3u / 备份)", systemImage: "doc.badge.plus")
                    }
                    .accessibilityIdentifier("plugins.add.file")
                    Button { showPaste = true } label: {
                        Label("粘贴插件或订阅内容", systemImage: "doc.on.clipboard")
                    }
                    .accessibilityIdentifier("plugins.add.paste")
                    Divider()
                    Button { subText = ""; showSub = true } label: {
                        Label("添加订阅地址", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .accessibilityIdentifier("plugins.sub.add")
                    Divider()
                    Toggle("允许不安全的订阅/插件地址", isOn: Binding(
                        get: { PluginInstaller.allowInsecureURLs },
                        set: { PluginInstaller.allowInsecureURLs = $0 }
                    ))
                    .accessibilityIdentifier("plugins.allowInsecure")
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(STVTheme.onAccent)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(STVTheme.accent))
                }
                .accessibilityLabel("导入插件或订阅")
                .accessibilityIdentifier("plugins.add.menu")
            }
        }
    }

    // MARK: - Health Overview Strip

    private func healthStrip(allVisible: [InstalledPlugin], updatableCount: Int) -> some View {
        let enabledCount = allVisible.filter(\.enabled).count
        let errPlugins = allVisible.filter { isErrorPlugin($0) }.count
        let deadSubs = store.subscriptions.filter { $0.error != nil }.count
        let issueTotal = errPlugins + deadSubs

        return HStack(spacing: 10) {
            metricCard(
                label: "已启用",
                value: "\(enabledCount)",
                suffix: "/ \(allVisible.count)",
                tint: STVTheme.text,
                active: mode == .channels && statusFilter == .all
            ) {
                DS.tick()
                withAnimation(DS.select) { mode = .channels; statusFilter = .all }
            }

            metricCard(
                label: "可更新",
                value: "\(updatableCount)",
                suffix: updatableCount > 0 ? "个" : "",
                tint: updatableCount > 0 ? STVTheme.accent : STVTheme.secondary,
                active: mode == .channels && statusFilter == .updatable
            ) {
                DS.tick()
                withAnimation(DS.select) {
                    mode = .channels
                    statusFilter = statusFilter == .updatable ? .all : .updatable
                }
            }

            metricCard(
                label: issueTotal > 0 ? "异常 / 失效" : "订阅源",
                value: issueTotal > 0 ? "\(issueTotal)" : "\(store.subscriptions.count)",
                suffix: issueTotal > 0 ? "项" : "正常",
                tint: issueTotal > 0 ? DSTone.danger : STVTheme.ok,
                active: (issueTotal > 0 && ((mode == .channels && statusFilter == .error) || (mode == .subs && subFilter == .failed))) || (issueTotal == 0 && mode == .subs)
            ) {
                DS.tick()
                withAnimation(DS.select) {
                    if errPlugins > 0 {
                        mode = .channels
                        statusFilter = statusFilter == .error ? .all : .error
                    } else if deadSubs > 0 {
                        mode = .subs
                        subFilter = .failed
                    } else {
                        mode = .subs
                    }
                }
            }
        }
    }

    private func metricCard(label: String, value: String, suffix: String, tint: Color, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.system(size: 11.5, weight: .medium)).foregroundStyle(STVTheme.secondary).lineLimit(1)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(value).font(.system(size: 19, weight: .bold).monospacedDigit()).foregroundStyle(tint).lineLimit(1)
                    if !suffix.isEmpty {
                        Text(suffix).font(.system(size: 11.5, weight: .medium)).foregroundStyle(STVTheme.tertiary).lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(active ? STVTheme.accentSoft : STVTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(active ? STVTheme.accentLine : STVTheme.cardBorder, lineWidth: 1))
        }
        .buttonStyle(PressScale(scale: 0.98))
    }

    // MARK: - Mode 1: Channel Workbench (6 Collapsible Buckets, Fully Virtualized)

    @ViewBuilder private func channelsModeContent(
        allVisible: [InstalledPlugin],
        filtered: [InstalledPlugin],
        grouped: [PluginType: [InstalledPlugin]],
        activeTypes: [PluginType],
        autoExpand: Bool,
        updIDs: Set<String>
    ) -> some View {
        // Search + Filter Chips + Expand Controls
        Group {
            if !allVisible.isEmpty {
                DSTextField("搜索插件名 / ID / 作者 / 订阅来源…", text: $query, icon: "magnifyingglass")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, 16).padding(.top, 12)

                statusFilterBar(allVisible: allVisible, updatableCount: updIDs.count)
                    .padding(.top, 10)

                if !updIDs.isEmpty && statusFilter == .all && query.isEmpty && !batchMode {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 15)).foregroundStyle(STVTheme.accent)
                        Text("\(updIDs.count) 个插件有新版本可更新").font(.system(size: 13, weight: .medium)).foregroundStyle(STVTheme.text)
                        Spacer(minLength: 4)
                        Button {
                            DS.tick()
                            withAnimation(DS.select) { statusFilter = .updatable }
                        } label: {
                            MiniButtonLabel(title: "查看更新")
                        }
                        .buttonStyle(PressScale())
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(STVTheme.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 16).padding(.top, 10)
                }

                if batchMode {
                    HStack(spacing: 10) {
                        Text("已选 \(selectedIDs.count) / 当前 \(filtered.count)")
                            .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(STVTheme.text)
                        Spacer(minLength: 4)
                        Button("全选当前") {
                            DS.tick()
                            selectedIDs.formUnion(filtered.map(\.id))
                        }
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(STVTheme.accent)
                        Button("反选") {
                            DS.tick()
                            for p in filtered {
                                if selectedIDs.contains(p.id) { selectedIDs.remove(p.id) } else { selectedIDs.insert(p.id) }
                            }
                        }
                        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(STVTheme.secondary)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(STVTheme.glass, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 16).padding(.top, 10)
                } else if !autoExpand && activeTypes.count > 1 {
                    HStack(spacing: 12) {
                        Text("按内容频道收纳（\(activeTypes.count) 组）")
                            .font(.system(size: 12)).foregroundStyle(STVTheme.tertiary)
                        Spacer(minLength: 0)
                        Button("全部展开") {
                            DS.tick()
                            withAnimation(DS.select) { expandedTypes = Set(activeTypes) }
                        }
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(STVTheme.secondary)
                        Button("全部收起") {
                            DS.tick()
                            withAnimation(DS.select) { expandedTypes.removeAll() }
                        }
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(STVTheme.secondary)
                    }
                    .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 2)
                }
            }
        }
        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)

        if allVisible.isEmpty {
            DSEmptyState(
                "还没有安装插件",
                systemImage: "puzzlepiece.extension",
                message: "点击右上角「+」通过订阅链接、网址或本地 .idjplugin 导入，App 保持零内置纯净。",
                actionTitle: "添加订阅 / 网址"
            ) { urlText = ""; showURL = true }
                .padding(.top, 36)
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
        } else if activeTypes.isEmpty {
            DSEmptyState(
                "没有匹配的插件",
                systemImage: "magnifyingglass",
                message: "可以清空搜索关键词或切回「全部」筛选。",
                actionTitle: "重置筛选"
            ) { query = ""; statusFilter = .all }
                .padding(.top, 28)
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
        } else {
            ForEach(activeTypes, id: \.self) { type in
                let bucketItems = grouped[type] ?? []
                let isOpen = autoExpand || expandedTypes.contains(type)

                // Bucket Header Row (standalone List item)
                bucketHeaderRow(type: type, items: bucketItems, isOpen: isOpen, updIDs: updIDs)
                    .padding(.horizontal, 14)
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: isOpen ? 0 : 2, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(
                        CardSlice(first: true, last: !isOpen)
                            .padding(.top, 10)
                            .padding(.horizontal, 16)
                    )

                // Expanded Plugin Rows (EACH plugin is its own virtualized List cell!)
                if isOpen {
                    ForEach(Array(bucketItems.enumerated()), id: \.element.id) { idx, p in
                        pluginWorkbenchRow(p, hasUpdate: updIDs.contains(p.id))
                            .overlay(alignment: .top) { Hairline().padding(.leading, batchMode ? 44 : 28) }
                            .padding(.horizontal, 14)
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: idx == bucketItems.count - 1 ? 2 : 0, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(
                                CardSlice(first: false, last: idx == bucketItems.count - 1)
                                    .padding(.horizontal, 16)
                            )
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if !batchMode {
                                    Button(role: .destructive) {
                                        store.uninstall(p.id)
                                        message = "已卸载 \(p.manifest.name)"
                                    } label: { Label("卸载", systemImage: "trash") }
                                }
                            }
                    }
                }
            }
        }

        // Bundled fallback (only if app bundle ships any)
        let rec = recommended
        if !rec.isEmpty && query.isEmpty && statusFilter == .all {
            let missingRec = rec.filter { store.plugin($0.manifest.id) == nil }
            Group {
                HStack {
                    Text("内置推荐").font(.system(size: 13, weight: .semibold)).foregroundStyle(STVTheme.secondary)
                    Spacer()
                    if missingRec.count > 1 {
                        Button("一键安装（\(missingRec.count)）") { installAllBundled(missingRec) }
                            .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(STVTheme.accent)
                    }
                }
                .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 4)
            }
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
            ForEach(Array(rec.enumerated()), id: \.element.manifest.id) { i, b in
                HStack(spacing: 12) {
                    DSRowLabel(title: b.manifest.name, subtitle: b.manifest.description)
                    if store.plugin(b.manifest.id) != nil {
                        Text("已安装").dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.secondary)
                    } else {
                        Button { prepare { try PluginInstaller.prepare(bundle: b.data, origin: "内置：" + b.name) } } label: { MiniButtonLabel(title: "安装") }
                            .buttonStyle(PressScale())
                    }
                }
                .padding(.vertical, 10).padding(.horizontal, 14)
                .overlay(alignment: .top) { if i > 0 { Hairline() } }
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(CardSlice(first: i == 0, last: i == rec.count - 1).padding(.horizontal, 16))
            }
        }
    }

    private func statusFilterBar(allVisible: [InstalledPlugin], updatableCount: Int) -> some View {
        let onCount = allVisible.filter(\.enabled).count
        let offCount = allVisible.count - onCount
        let errCount = allVisible.filter { isErrorPlugin($0) }.count
        let loginCount = allVisible.filter { $0.manifest.allowsLogin }.count
        let adultCount = allVisible.filter { $0.manifest.adult }.count

        let chips: [(StatusFilter, String)] = [
            (.all, "全部 \(allVisible.count)"),
            (.on, "已启用 \(onCount)"),
            (.off, "已停用 \(offCount)"),
        ] + (updatableCount > 0 ? [(.updatable, "可更新 \(updatableCount)")] : [])
          + (errCount > 0 ? [(.error, "异常 \(errCount)")] : [])
          + (loginCount > 0 ? [(.login, "支持登录 \(loginCount)")] : [])
          + (adultCount > 0 ? [(.adult, "18+ \(adultCount)")] : [])

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips, id: \.0) { f, title in
                    Button {
                        DS.tick()
                        withAnimation(DS.select) { statusFilter = f }
                    } label: { Text(title) }
                        .buttonStyle(ToneChipStyle(on: statusFilter == f, small: true))
                }
            }
            .padding(.horizontal, 16)
        }
        .compatScrollBounceBasedOnSize(axes: .horizontal)
        .mask(FadeMask())
    }

    private func bucketHeaderRow(type: PluginType, items: [InstalledPlugin], isOpen: Bool, updIDs: Set<String>) -> some View {
        let onCount = items.filter(\.enabled).count
        let updCount = items.filter { updIDs.contains($0.id) }.count
        let errCount = items.filter { isErrorPlugin($0) }.count
        let preview = items.prefix(3).map(\.manifest.name).joined(separator: "、") + (items.count > 3 ? " 等 \(items.count) 个" : "")

        return HStack(spacing: 12) {
            Button {
                DS.tick()
                withAnimation(DS.select) {
                    if expandedTypes.contains(type) { expandedTypes.remove(type) } else { expandedTypes.insert(type) }
                }
            } label: {
                HStack(spacing: 12) {
                    IconWell(systemName: type.iconName, size: 34, corner: 10, tint: type.tintColor, ground: type.softColor)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(type.label).font(.system(size: 15.5, weight: .bold)).foregroundStyle(STVTheme.text)
                            Text("\(onCount) 启用 / \(items.count)")
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(STVTheme.secondary)
                            if updCount > 0 { DSStatus(text: "\(updCount) 更新", tone: .accent) }
                            if errCount > 0 { DSStatus(text: "\(errCount) 异常", tone: .warn) }
                        }
                        if !isOpen {
                            Text(preview)
                                .font(.system(size: 12))
                                .foregroundStyle(STVTheme.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !batchMode {
                Button {
                    DS.tick()
                    let targetOn = onCount == 0
                    store.setEnabledBatch(Set(items.map(\.id)), targetOn)
                    message = "已\(targetOn ? "启用" : "停用")全部\(type.label)插件（\(items.count) 个）"
                } label: {
                    Text(onCount > 0 ? "全停" : "全开")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(onCount > 0 ? STVTheme.secondary : STVTheme.accent)
                        .padding(.horizontal, 10).frame(height: 26)
                        .background(Capsule().fill(onCount > 0 ? STVTheme.glass : STVTheme.accentSoft))
                }
                .buttonStyle(PressScale())
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(STVTheme.tertiary)
                .rotationEffect(.degrees(isOpen ? 90 : 0))
                .animation(DS.select, value: isOpen)
                .allowsHitTesting(false)
        }
        .padding(.vertical, 12)
    }

    private func pluginWorkbenchRow(_ p: InstalledPlugin, hasUpdate: Bool) -> some View {
        let origin = shortPluginOrigin(p.origin, subscriptions: store.subscriptions)
        let loggedIn = p.manifest.allowsLogin && accounts.profile(for: p.id) != nil
        let isErr = isErrorPlugin(p)
        let dotColor: Color = isErr ? DSTone.danger : (p.enabled ? STVTheme.ok : STVTheme.tertiary)
        let subUpdate = subscriptionUpdates[p.id]
        let pendingUpdate = updates.first { $0.manifest.id == p.id }

        return HStack(spacing: 10) {
            if batchMode {
                let checked = selectedIDs.contains(p.id)
                Button {
                    DS.tick()
                    if checked { selectedIDs.remove(p.id) } else { selectedIDs.insert(p.id) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(checked ? STVTheme.accent : STVTheme.tertiary)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(p.manifest.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(STVTheme.text).lineLimit(1)
                                Text("v\(p.manifest.version)").font(.system(size: 11.5)).foregroundStyle(STVTheme.tertiary)
                                if p.manifest.adult { DSTag(text: "18+") }
                            }
                            Text("\(origin) · \(p.enabled ? "已启用" : "已停用")")
                                .font(.system(size: 12)).foregroundStyle(STVTheme.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Button { activePluginID = p.id } label: {
                    HStack(spacing: 10) {
                        Circle().fill(dotColor).frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(p.manifest.name).font(.system(size: 15, weight: .medium)).foregroundStyle(STVTheme.text).lineLimit(1)
                                Text("v\(p.manifest.version)").font(.system(size: 11.5)).foregroundStyle(STVTheme.tertiary)
                                if hasUpdate {
                                    DSStatus(text: "→ \(pendingUpdate?.manifest.version ?? subUpdate?.version ?? "新版")", tone: .accent)
                                }
                                if loggedIn { DSStatus(text: "已登录", tone: .ok) }
                                if p.manifest.adult { DSTag(text: "18+") }
                            }
                            Text(p.disabledReason ?? "\(origin) · \(p.manifest.author.name)")
                                .font(.system(size: 12))
                                .foregroundStyle(isErr ? STVTheme.accentWarm : STVTheme.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScale(scale: 0.99))
                .accessibilityIdentifier("plugins.row.\(p.id)")

                if let pu = pendingUpdate {
                    Button { pending = pu } label: { MiniButtonLabel(title: "更新") }
                        .buttonStyle(PressScale())
                } else if let su = subUpdate {
                    Button {
                        prepare { try await PluginInstaller.prepare(manifestURL: su.url, origin: "订阅：" + su.subURL) }
                    } label: { MiniButtonLabel(title: "更新") }
                        .buttonStyle(PressScale())
                }

                DSSwitchControl(isOn: Binding(get: { p.enabled }, set: { store.setEnabled(p.id, $0) }), label: "启用 \(p.manifest.name)")
                    .accessibilityIdentifier("plugins.toggle.\(p.id)")
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder private func batchActionBar(_ filtered: [InstalledPlugin]) -> some View {
        ZStack {
            if batchMode {
                let emptySel = selectedIDs.isEmpty
                HStack(spacing: 8) {
                    Button {
                        let ids = selectedIDs
                        store.setEnabledBatch(ids, true)
                        selectedIDs.removeAll()
                        batchMode = false
                        message = "已批量启用 \(ids.count) 个插件"
                    } label: {
                        Text("启用").font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(emptySel ? STVTheme.tertiary : STVTheme.text)
                            .frame(maxWidth: .infinity, minHeight: 42).contentShape(Capsule())
                    }
                    .disabled(emptySel)
                    Button {
                        let ids = selectedIDs
                        store.setEnabledBatch(ids, false)
                        selectedIDs.removeAll()
                        batchMode = false
                        message = "已批量停用 \(ids.count) 个插件"
                    } label: {
                        Text("停用").font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(emptySel ? STVTheme.tertiary : STVTheme.text)
                            .frame(maxWidth: .infinity, minHeight: 42).contentShape(Capsule())
                    }
                    .disabled(emptySel)
                    Button { confirmBatchUninstall = true } label: {
                        Text(emptySel ? "卸载" : "卸载 (\(selectedIDs.count))")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(emptySel ? STVTheme.tertiary : DSTone.danger)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(Capsule().fill(emptySel ? Color.clear : DSTone.dangerSoft))
                            .contentShape(Capsule())
                    }
                    .disabled(emptySel)
                }
                .buttonStyle(PressScale())
                .padding(6)
                .dsBar(30)
                .padding(.horizontal, 20).padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    // MARK: - Mode 2: Two-Level Subscription Center

    @ViewBuilder private func subscriptionsModeContent() -> some View {
        let allSubs = store.subscriptions
        let list = filteredSubscriptions
        let deadCount = allSubs.filter { $0.error != nil }.count
        let updSubCount = allSubs.filter { subUpdatableCount($0) > 0 }.count

        Group {
            if !allSubs.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(STVTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动更新订阅源")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(STVTheme.text)
                        Text("启动或回到前台时每 6 小时静默刷新一次")
                            .font(.system(size: 11.5))
                            .foregroundStyle(STVTheme.tertiary)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: $store.autoRefreshSubscriptions)
                        .labelsHidden()
                        .tint(STVTheme.accent)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(STVTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.top, 12)

                DSTextField("搜索订阅源名称或域名…", text: $subQuery, icon: "magnifyingglass")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, 16).padding(.top, 10)

                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach([
                                (SubFilter.all, "全部 \(allSubs.count)"),
                                (SubFilter.updates, "有更新 \(updSubCount)"),
                                (SubFilter.failed, "失败 \(deadCount)"),
                            ], id: \.0) { f, title in
                                Button {
                                    DS.tick()
                                    withAnimation(DS.select) { subFilter = f }
                                } label: { Text(title) }
                                    .buttonStyle(ToneChipStyle(on: subFilter == f, small: true))
                            }
                        }
                        .padding(.leading, 16)
                    }
                    .compatScrollBounceBasedOnSize(axes: .horizontal)

                    if deadCount > 0 {
                        Button("清失效") {
                            let n = store.removeFailedSubscriptions()
                            message = "已清理 \(n) 个失效订阅源"
                        }
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DSTone.danger)
                    }

                    Button {
                        Task {
                            busy = "subs"
                            await store.refreshSubscriptions()
                            busy = nil
                            message = "已刷新全部 \(store.subscriptions.count) 个订阅源"
                        }
                    } label: {
                        Text(busy == "subs" ? "刷新中…" : "刷新全部")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(STVTheme.accent)
                            .padding(.trailing, 16)
                    }
                    .disabled(busy != nil)
                    .accessibilityIdentifier("plugins.sub.refresh")
                }
                .padding(.top, 10).padding(.bottom, 6)
            }
        }
        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)

        if allSubs.isEmpty {
            DSEmptyState(
                "还没有订阅源",
                systemImage: "antenna.radiowaves.left.and.right",
                message: "添加 subscription.json 订阅地址后，可以按分类挑装插件并一键检查更新。",
                actionTitle: "添加订阅地址"
            ) { subText = ""; showSub = true }
                .padding(.top, 36)
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
        } else if list.isEmpty {
            DSEmptyState("没有匹配的订阅源", systemImage: "magnifyingglass", actionTitle: "查看全部") {
                subQuery = ""; subFilter = .all
            }
            .padding(.top, 28)
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
        } else {
            ForEach(Array(list.enumerated()), id: \.element.url) { idx, s in
                subscriptionSummaryRow(s)
                    .overlay(alignment: .top) { if idx > 0 { Hairline().padding(.leading, 36) } }
                    .padding(.horizontal, 14)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(CardSlice(first: idx == 0, last: idx == list.count - 1).padding(.horizontal, 16))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            store.removeSubscription(s.url)
                            message = "已移除订阅源"
                        } label: { Label("删除", systemImage: "trash") }
                    }
            }
        }
    }

    private func subscriptionSummaryRow(_ s: PluginSubscription) -> some View {
        let total = subVisibleEntries(s).count
        let inst = subInstalledCount(s)
        let missing = max(0, total - inst)
        let upd = subUpdatableCount(s)
        let host = URL(string: s.url)?.host ?? s.url

        return Button {
            activeSubURL = s.url
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(s.error != nil ? DSTone.danger : STVTheme.ok)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(s.name.isEmpty ? host : s.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(STVTheme.text)
                            .lineLimit(1)
                        if upd > 0 { DSStatus(text: "\(upd) 更新", tone: .accent) }
                        if s.error != nil { DSStatus(text: "失败", tone: .warn) }
                    }
                    Text(s.error ?? "共 \(total) 个插件 · 已装 \(inst) · 未装 \(missing)")
                        .font(.system(size: 12.5))
                        .foregroundStyle(s.error != nil ? STVTheme.accentWarm : STVTheme.secondary)
                        .lineLimit(1)
                    Text(s.url)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(STVTheme.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(STVTheme.tertiary)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.99))
    }

    // MARK: - Actions (preserved intact)

    private static let iosNativeBundledIDs: Set<String> = [
        "com.iduanju.hongguo", "com.iduanju.huangguo",
        "com.idj.bundled.jable", "com.idj.bundled.missav", "com.idj.bundled.hanime1", "com.idj.bundled.eporner",
        "com.idj.bundled.xvideos", "com.idj.bundled.xnxx", "com.idj.bundled.pornhub", "com.idj.bundled.youporn",
        "com.idj.bundled.redtube", "com.idj.bundled.hqporner",
    ]
    private var recommended: [(name: String, manifest: PluginManifest, data: Data)] {
        bundled.filter {
            !Self.iosNativeBundledIDs.contains($0.manifest.id)
                && (!$0.manifest.adult || ($0.manifest.type == .comic ? gate.showAdultManga : gate.unlocked))
        }
    }

    private func pickPluginFile(accumulating: BatchInstall? = nil) async {
        let urls = await SystemFilePicker.pick(types: [.json, .data, .plainText, .item], multiple: true)
        guard !urls.isEmpty else {
            if let accumulating { batch = accumulating }
            return
        }
        busy = "prepare"; message = nil
        var prepared: [PendingInstall] = accumulating?.items ?? []
        var failures: [String] = accumulating?.failed ?? []
        for url in urls {
            do {
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try SystemFilePicker.readAndClean(url, maxBytes: 64 << 20)
                }.value
                let d = loaded.data
                let file = loaded.name
                if AppBackup.isBackupData(d) {
                    message = try await AppBackup.restore(from: d).toastText
                    continue
                }
                if let list = String(data: d, encoding: .utf8), M3UImport.isChannelList(list) {
                    let baseName = (file as NSString).deletingPathExtension
                    prepared.append(try await Task.detached { try PluginInstaller.prepareM3U(list, url: nil, name: baseName, origin: "文件：" + file) }.value)
                } else {
                    prepared.append(try await Task.detached { try PluginInstaller.prepare(bundle: d, origin: "文件：" + file) }.value)
                }
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        busy = nil
        try? await Task.sleep(nanoseconds: 500_000_000)
        if prepared.count == 1, failures.isEmpty {
            pending = prepared[0]
        } else if !prepared.isEmpty {
            batch = BatchInstall(items: prepared, failed: failures)
        } else if let first = failures.first {
            message = first
        }
    }

    private func prepare(_ work: @escaping () async throws -> PendingInstall) {
        busy = "prepare"; message = nil
        Task {
            do { let p = try await Task.detached { try await work() }.value; pending = p }
            catch { message = error.localizedDescription }
            busy = nil
        }
    }

    private func installAllBundled(_ list: [(name: String, manifest: PluginManifest, data: Data)]) {
        busy = "prepare"; message = nil
        Task {
            var prepared: [PendingInstall] = []
            var failures: [String] = []
            for b in list {
                do { prepared.append(try await Task.detached { try PluginInstaller.prepare(bundle: b.data, origin: "内置：" + b.name) }.value) }
                catch { failures.append("\(b.manifest.name)：\(error.localizedDescription)") }
            }
            busy = nil
            if prepared.isEmpty { message = "全部安装失败：" + (failures.first ?? "未知错误"); return }
            batch = BatchInstall(items: prepared, failed: failures)
        }
    }

    private func interpret(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        busy = "prepare"; message = nil
        Task {
            do {
                let interpreted = try await Task.detached { try await PluginInstaller.interpret(t) }.value
                switch interpreted {
                case .plugin(let p): pending = p
                case .subscription(let u):
                    try await store.addSubscription(u)
                    mode = .subs
                    message = "已添加订阅源，点击可按分类挑装插件"
                }
            } catch { message = error.localizedDescription }
            busy = nil
        }
    }

    private func checkUpdates() async {
        busy = "update"; message = nil
        await store.refreshSubscriptions()
        updates = await store.checkUpdates()
        busy = nil
        let totalUpd = updatableIDs.count
        message = totalUpd == 0 ? "所有插件都是最新版本" : "发现 \(totalUpd) 个插件可更新"
    }

    private func note(_ t: String) -> some View {
        Text(t).dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.tertiary).lineSpacing(3).padding(.horizontal, 20)
    }

    private func banner(_ t: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle").font(.system(size: 15, weight: .medium)).foregroundStyle(STVTheme.accent)
            Text(t).dsFont(13.5, relativeTo: .subheadline).foregroundStyle(STVTheme.text).textSelection(.enabled).accessibilityIdentifier("plugins.message")
            Spacer(minLength: 0)
            Button { message = nil } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(STVTheme.tertiary).frame(width: 28, height: 28).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityLabel("关闭")
        }
        .padding(13)
        .background(STVTheme.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
        .transition(.opacity)
    }
}

