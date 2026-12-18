import SwiftUI

enum SearchScopeMode: Hashable {
    case all
    case folder(String)
    case single(DramaSource)
}

struct SearchResultGroup: Identifiable, Hashable {
    let key: String
    let items: [HGSeries]
    var id: String { key }
    var primary: HGSeries { items[0] }
    var sourceCount: Int { items.count }
}

enum SearchResultGrouper {
    private static let noiseBracketRegex = try! NSRegularExpression(
        pattern: #"[\(\[\{【（]([^)\]}】）]{1,18})[\)\]\}】）]"#,
        options: [.caseInsensitive]
    )
    private static let noiseInnerRegex = try! NSRegularExpression(
        pattern: #"^(?:hd|bd|4k|8k|1080p|720p|480p|tc|ts|cam|web[- ]?dl|bluray|dvd|uhd|hdr|dolby|国语|粤语|英语|日语|韩语|原声|双语|中字|中英双字|中英字幕|繁中|简中|高清|超清|蓝光|标清|全集|完结|已完结|全\d+集|更新至?\d+集|第\d+集|未删减|删减版|完整版|抢先版|修复版|导演剪辑版|剧场版|纯享版|解说|[\s·/／\-_|,，]+)+$"#,
        options: [.caseInsensitive]
    )
    private static let trailingNoiseRegex = try! NSRegularExpression(
        pattern: #"(?:[\s\-_/·]+(?:hd|bd|4k|1080p|720p|tc|ts|国语|粤语|双语|中字|高清|超清|蓝光|全集|完结|未删减|抢先版|完整版|更新至?\d+集|全\d+集))+$"#,
        options: [.caseInsensitive]
    )
    private static let seasonZhRegex = try! NSRegularExpression(
        pattern: #"第([一二三四五六七八九十百\d]+)([季部])"#,
        options: []
    )
    private static let seasonEnRegex = try! NSRegularExpression(
        pattern: #"(?:^|[\s\-_])(?:season\s*|s)0?(\d{1,2})(?=$|[\s\-_])"#,
        options: [.caseInsensitive]
    )

    static func normalizeTitle(_ raw: String) -> String {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return "" }
        var s = base.precomposedStringWithCompatibilityMapping.lowercased()

        // Strip bracketed quality/language/status tags while preserving meaningful brackets like (第二季)
        let matches = noiseBracketRegex.matches(in: s, range: NSRange(s.startIndex..., in: s))
        for m in matches.reversed() {
            guard m.numberOfRanges >= 2,
                  let fullRange = Range(m.range(at: 0), in: s),
                  let innerRange = Range(m.range(at: 1), in: s) else { continue }
            let inner = String(s[innerRange]).trimmingCharacters(in: .whitespaces)
            if !inner.isEmpty,
               noiseInnerRegex.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)) != nil {
                s.replaceSubrange(fullRange, with: " ")
            }
        }

        // Strip trailing noise tokens
        let tRange = NSRange(s.startIndex..., in: s)
        s = trailingNoiseRegex.stringByReplacingMatches(in: s, range: tRange, withTemplate: "")

        // Normalize Chinese season numerals (第一季 -> 第1季)
        let sMatches = seasonZhRegex.matches(in: s, range: NSRange(s.startIndex..., in: s))
        for m in sMatches.reversed() {
            guard m.numberOfRanges >= 3,
                  let fullRange = Range(m.range(at: 0), in: s),
                  let numRange = Range(m.range(at: 1), in: s),
                  let unitRange = Range(m.range(at: 2), in: s) else { continue }
            let numStr = String(s[numRange])
            let unit = String(s[unitRange])
            if let n = parseSeasonNumber(numStr) {
                s.replaceSubrange(fullRange, with: "第\(n)\(unit)")
            }
        }

        // Normalize English S2 / Season 2 -> 第2季
        let eMatches = seasonEnRegex.matches(in: s, range: NSRange(s.startIndex..., in: s))
        for m in eMatches.reversed() {
            guard m.numberOfRanges >= 2,
                  let fullRange = Range(m.range(at: 0), in: s),
                  let numRange = Range(m.range(at: 1), in: s),
                  let n = Int(s[numRange]), n > 0 else { continue }
            s.replaceSubrange(fullRange, with: "第\(n)季")
        }

        // Keep letters and numbers only
        let cleaned = String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return cleaned.isEmpty ? base.lowercased() : cleaned
    }

    private static func parseSeasonNumber(_ raw: String) -> Int? {
        if let n = Int(raw) { return n }
        let digits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        if raw == "十" { return 10 }
        if raw.contains("十") {
            let parts = raw.split(separator: "十", omittingEmptySubsequences: false)
            let tens = parts.first.flatMap { $0.isEmpty ? 1 : $0.first.flatMap { digits[$0] } } ?? 1
            let ones = parts.count > 1 ? (parts[1].first.flatMap { digits[$0] } ?? 0) : 0
            return tens * 10 + ones
        }
        return raw.first.flatMap { digits[$0] }
    }

    static func group(_ items: [HGSeries], pinnedSourceRawValues: Set<String> = []) -> [SearchResultGroup] {
        var order: [String] = []
        var buckets: [String: [HGSeries]] = [:]
        var seenItemKeys: [String: Set<String>] = [:]

        for item in items {
            let key = normalizeTitle(item.title)
            let dedupId = item.source.rawValue + "|" + item.seriesId
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
                seenItemKeys[key] = []
            }
            if seenItemKeys[key]?.insert(dedupId).inserted == true {
                buckets[key]?.append(item)
            }
        }

        return order.compactMap { key in
            guard let list = buckets[key], !list.isEmpty else { return nil }
            let ranked = list.enumerated().sorted { lhs, rhs in
                let a = lhs.element, b = rhs.element
                let pa = pinnedSourceRawValues.contains(a.source.rawValue)
                let pb = pinnedSourceRawValues.contains(b.source.rawValue)
                if pa != pb { return pa }
                let ca = !a.cover.isEmpty, cb = !b.cover.isEmpty
                if ca != cb { return ca }
                if a.episodeCount != b.episodeCount { return a.episodeCount > b.episodeCount }
                return lhs.offset < rhs.offset
            }.map(\.element)
            return SearchResultGroup(key: key, items: ranked)
        }
    }
}

enum PinyinMatcher {
    private static var cache: [String: (full: String, initials: String)] = [:]
    private static let lock = NSLock()

    static func tokens(for text: String) -> (full: String, initials: String) {
        lock.lock()
        if let hit = cache[text] { lock.unlock(); return hit }
        lock.unlock()

        let mutable = NSMutableString(string: text) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
        let latin = (mutable as String).lowercased()
        let parts = latin.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let full = parts.joined()
        let initials = String(parts.compactMap(\.first))
        let res = (full, initials)

        lock.lock()
        if cache.count > 512 { cache.removeAll() }
        cache[text] = res
        lock.unlock()
        return res
    }

    static func matches(_ candidate: String, rawId: String = "", query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        if candidate.localizedCaseInsensitiveContains(q) || rawId.localizedCaseInsensitiveContains(q) {
            return true
        }
        let py = tokens(for: candidate)
        return py.initials.contains(q) || py.full.contains(q)
    }
}

struct SearchView: View {
    var pushed = false
    var initialQuery: String? = nil
    var initialSource: DramaSource? = nil
    var initialFolderID: String? = nil
    var startEditingHistory = false
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var submitted = ""
    @State private var source: DramaSource
    @State private var scopeMode: SearchScopeMode
    @State private var showSourcePicker = false
    @AppStorage("stv.search.groupSameTitle") private var groupSameTitle = true
    @State private var pickedGroup: SearchResultGroup? = nil
    @StateObject private var pager = Pager()
    @State private var suggestions: [HGSeries] = []
    @State private var suggestionTask: Task<Void, Never>?
    @State private var hot: [HGSeries] = []
    @State private var hotError: Error?
    @State private var discoverSeed = 0
    /// 搜索发现 picks for the current seed (shuffled once, not per body).
    @State private var discover: [String] = []
    @State private var editingHistory = false
    @FocusState private var searchFocused: Bool
    @State private var didAutoFocus = false
    @Environment(\.layoutMetrics) private var layout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var gate = SourceGate.shared
    @ObservedObject private var pluginStore = PluginStore.shared

    @MainActor
    init(pushed: Bool = false, initialQuery: String? = nil, initialSource: DramaSource? = nil, initialFolderID: String? = nil, startEditingHistory: Bool = false) {
        self.pushed = pushed
        let trimmedInitial = initialQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialQuery = trimmedInitial?.isEmpty == false ? trimmedInitial : nil
        self.initialSource = initialSource
        self.initialFolderID = initialFolderID
        self.startEditingHistory = startEditingHistory
        let resolved: DramaSource = {
            if let initialSource, SourceGate.shared.searchSources.contains(initialSource) { return initialSource }
            #if DEBUG
            if let s = DramaSource(rawValue: ProcessInfo.processInfo.environment["STV_SEARCH_SOURCE"] ?? "") { return s }
            #endif
            return SourceGate.shared.searchSources.first ?? .hongguo
        }()
        _source = State(initialValue: resolved)
        if let fid = initialFolderID, SourceGate.shared.homeFolders.contains(where: { $0.id == fid }) {
            _scopeMode = State(initialValue: .folder(fid))
        } else if initialSource != nil {
            _scopeMode = State(initialValue: .single(resolved))
        } else {
            _scopeMode = State(initialValue: SourceGate.shared.searchSources.count > 1 ? .all : .single(resolved))
        }
        _query = State(initialValue: trimmedInitial ?? "")
    }

    private func displayName(for s: DramaSource) -> String {
        SourceGate.shared.displayLabel(for: "site:" + s.rawValue, fallback: s.label)
    }

    private var activeScopeTitle: String {
        switch scopeMode {
        case .all:
            return "全站并发"
        case .folder(let fid):
            if let f = gate.homeFolders.first(where: { $0.id == fid }) {
                return "「\(f.name)」组内"
            }
            return displayName(for: source)
        case .single(let s):
            return displayName(for: s)
        }
    }

    private var atMentionCandidates: [DramaSource] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("@"), !trimmed.contains(" ") else { return [] }
        let kw = String(trimmed.dropFirst())
        return gate.searchSources.filter { s in
            PinyinMatcher.matches(displayName(for: s), rawId: s.rawValue, query: kw)
        }.prefix(6).map { $0 }
    }

    private var searchPlaceholder: String {
        gate.searchSources.isEmpty ? "请先安装片源插件" : "搜索\(activeScopeTitle)（支持 @片源 语法）"
    }

    private var searchActive: Bool {
        pushed || searchFocused || !query.isEmpty || !submitted.isEmpty
    }

    var body: some View {
        ScrollView {
            if gate.searchSources.isEmpty {
                VStack(spacing: 16) {
                    DSEmptyState("暂未安装片源插件", systemImage: "puzzlepiece.extension", message: "请前往「我的 → 插件」安装视频、短剧或直播插件后再进行搜索。")
                    NavigationLink(value: Route.plugins) { PillButtonLabel(title: "前往插件管理") }.buttonStyle(PressScale())
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 72)
            } else if submitted.isEmpty {
                if !suggestions.isEmpty {
                    suggestionList
                        .transition(DS.transition(.move(edge: .bottom).combined(with: .opacity), reduce: reduceMotion))
                } else {
                    landing
                        .transition(.opacity)
                }
            } else {
                results
                    .transition(DS.transition(.move(edge: .bottom).combined(with: .opacity), reduce: reduceMotion))
            }
        }
        .animation(DS.motion(DS.select, reduce: reduceMotion), value: submitted)
        .animation(DS.motion(DS.select, reduce: reduceMotion), value: suggestions.isEmpty)
        .scrollDismissesKeyboard(.immediately)
        .liquidTopBar(collapsible: !searchFocused && !submitted.isEmpty) {
            let sources = gate.searchSources
            VStack(alignment: .leading, spacing: 6) {
                if !pushed && !searchActive {
                    Text("搜索")
                        .dsFont(24, .heavy, relativeTo: .title2)
                        .foregroundStyle(STVTheme.text)
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                        .transition(DS.transition(.move(edge: .top).combined(with: .opacity), reduce: reduceMotion))
                }

                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(STVTheme.secondary)
                            .accessibilityHidden(true)
                        TextField(searchPlaceholder, text: $query, prompt: Text(searchPlaceholder).foregroundColor(STVTheme.tertiary))
                            .focused($searchFocused)
                            .submitLabel(.search)
                            .onSubmit(submit)
                            .font(.system(size: 16))
                            .foregroundStyle(STVTheme.text)
                            .tint(STVTheme.accent)
                            .accessibilityIdentifier("search.input")
                        if !query.isEmpty {
                            Button {
                                query = ""
                                searchFocused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(STVTheme.tertiary)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除")
                            .transition(DS.transition(.scale(scale: 0.6).combined(with: .opacity), reduce: reduceMotion))
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 8)
                    .frame(height: 44)
                    .ymControlSurface(Capsule(style: .continuous), floating: true)

                    if searchActive {
                        Button("取消") {
                            if pushed && query.isEmpty && submitted.isEmpty {
                                searchFocused = false
                                dismiss()
                            } else {
                                withAnimation(DS.motion(DS.continuityDrawer, reduce: reduceMotion)) {
                                    query = ""
                                    submitted = ""
                                    suggestions = []
                                    searchFocused = false
                                }
                                if pushed { dismiss() }
                            }
                        }
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(STVTheme.accent)
                        .buttonStyle(.plain)
                        .transition(DS.transition(.move(edge: .trailing).combined(with: .opacity), reduce: reduceMotion))
                    }
                }
                .padding(.horizontal, 16)
                .animation(DS.geometryMotion(DS.continuityDrawer, reduce: reduceMotion), value: searchActive)
                .animation(DS.geometryMotion(DS.select, reduce: reduceMotion), value: query.isEmpty)

                if !atMentionCandidates.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 7) {
                            Text("@锁定片源:")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(STVTheme.secondary)
                            ForEach(atMentionCandidates, id: \.self) { cand in
                                Button {
                                    DS.tick()
                                    source = cand
                                    scopeMode = .single(cand)
                                    query = ""
                                } label: {
                                    Text(displayName(for: cand))
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(STVTheme.accent)
                                        .padding(.horizontal, 11).frame(height: 28)
                                        .background(STVTheme.accentSoft, in: Capsule())
                                }
                                .buttonStyle(PressScale())
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                if sources.count > 1 {
                    smartSourceStrip(sources: sources)
                }
            }
            .padding(.top, 4).padding(.bottom, 8)
            .animation(DS.geometryMotion(DS.continuityDrawer, reduce: reduceMotion), value: searchActive)
        }
        .sheet(isPresented: $showSourcePicker) {
            SearchSourcePickerSheet(
                sources: gate.searchSources,
                folders: gate.homeFolders,
                activeScope: scopeMode,
                displayName: displayName(for:),
                onSelectScope: { nextScope in
                    scopeMode = nextScope
                    if case .single(let s) = nextScope { source = s }
                    retriggerSearchIfNeeded()
                }
            )
        }
        .sheet(item: $pickedGroup) { group in
            SearchGroupSourcesSheet(
                group: group,
                displayName: displayName(for:),
                onSelect: { selected in
                    pickedGroup = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        Router.push(.series(selected))
                    }
                }
            )
        }
        .background(STVTheme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task {
            if startEditingHistory { editingHistory = true }
            if let q = initialQuery, submitted.isEmpty, !q.isEmpty { query = q; submit() }
            else if pushed && !startEditingHistory && !didAutoFocus {
                // Only auto-focus on first appearance: re-running on pop back
                // from detail re-raised the keyboard and flipped the top bar
                // mid-transition, making the return feel stuttery.
                didAutoFocus = true
                searchFocused = true
            }
            if hot.isEmpty { await loadHot() }
        }
        .onDisappear {
            suggestionTask?.cancel()
        }
        .compatOnChange(of: query) { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !submitted.isEmpty && trimmed != submitted { submitted = "" }
            updateSuggestions(value)
        }
        .compatOnChange(of: scopeMode) { _ in
            suggestionTask?.cancel()
            suggestions = []
            retriggerSearchIfNeeded()
        }
        .compatOnChange(of: source) {
            suggestionTask?.cancel()
            suggestions = []
            if case .single(let cur) = scopeMode, cur != source {
                scopeMode = .single(source)
            }
        }
        .compatOnChange(of: gate.searchSources) {
            if let first = gate.searchSources.first, !gate.searchSources.contains(source) { source = first }
        }
        .compatOnChange(of: pluginStore.revision) {
            if let first = gate.searchSources.first, !gate.searchSources.contains(source) { source = first }
            Task { await loadHot() }
        }
        .compatOnChange(of: hot.count) { reshuffle() }
        .compatOnChange(of: discoverSeed) { reshuffle() }
    }

    // MARK: landing

    private func reshuffle() {
        guard hot.count > 3 else { discover = []; return }
        var rng = SeededRNG(seed: UInt64(discoverSeed + 1))
        withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { discover = Array(hot.dropFirst(3).map(\.title).shuffled(using: &rng).prefix(8)) }
    }

    @ViewBuilder private var landing: some View {
        VStack(alignment: .leading, spacing: 20) {
            SearchHistorySection(editing: $editingHistory, pick: pick)
            if !discover.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(title: "搜索发现") {
                        Button { discoverSeed += 1 } label: {
                            Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 15, weight: .medium)).foregroundStyle(STVTheme.secondary)
                                .contentShape(Rectangle().inset(by: -12))
                        }
                        .buttonStyle(PressScale()).accessibilityLabel("换一批")
                    }
                    ChipFlow(items: discover, accent: { t in t == discover.first ? "热" : (discover.count > 1 && t == discover[1] ? "荐" : nil) }) { pick($0) }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "搜索实时排行")
                if let hotError, hot.isEmpty { ErrorStateView(error: hotError) { Task { await loadHot() } } }
                else if hot.isEmpty {
                    HStack(spacing: 8) { ForEach(0..<3, id: \.self) { _ in ShimmerBlock().aspectRatio(0.6, contentMode: .fit) } }.padding(.horizontal, 16)
                } else {
                    HStack(spacing: 8) {
                        ForEach(0..<min(3, hot.count), id: \.self) { i in TopRankCard(series: hot[i], rank: i + 1) }
                    }.padding(.horizontal, 16)
                    LazyVGrid(columns: layout.wideGridItems(spacing: 14), spacing: 14) {
                        ForEach(Array(hot.dropFirst(3).enumerated()), id: \.element.id) { i, s in CompactRankRow(series: s, rank: i + 4) }
                    }.padding(.horizontal, 16)
                }
            }
        }.padding(.vertical, 8)
    }

    // MARK: results

    private var isMultiSourceScope: Bool {
        if case .single = scopeMode { return false }
        return true
    }

    @ViewBuilder private var results: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let e = pager.error, pager.items.isEmpty { ErrorStateView(error: e) { run() } }
            else if !pager.isLoading && pager.items.isEmpty {
                DSEmptyState("无搜索结果", systemImage: "magnifyingglass", message: "没有找到与“\(submitted)”相关的内容")
            } else if isMultiSourceScope && !pager.items.isEmpty {
                let groups = SearchResultGrouper.group(pager.items, pinnedSourceRawValues: Set(gate.pinnedSearchSources))
                HStack(spacing: 8) {
                    Text(groupSameTitle
                         ? "已聚合 \(groups.count) 部（共 \(pager.items.count) 条）"
                         : "平铺显示 · 共 \(pager.items.count) 条")
                        .dsFont(12.5, .medium, relativeTo: .footnote)
                        .foregroundStyle(STVTheme.secondary)
                    Spacer(minLength: 0)
                    Button {
                        DS.tick()
                        withAnimation(DS.select) { groupSameTitle.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: groupSameTitle ? "square.stack.3d.up.fill" : "square.grid.2x2")
                                .font(.system(size: 11, weight: .semibold))
                            Text(groupSameTitle ? "同名聚合" : "平铺显示")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(groupSameTitle ? STVTheme.accent : STVTheme.secondary)
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(groupSameTitle ? STVTheme.accentSoft : STVTheme.glass, in: Capsule())
                        .overlay(Capsule().strokeBorder(groupSameTitle ? STVTheme.accentLine : STVTheme.cardBorder, lineWidth: 0.8))
                    }
                    .buttonStyle(PressScale())
                    .accessibilityIdentifier("search.groupToggle")
                }
                .padding(.horizontal, 16)

                if groupSameTitle {
                    GroupedSearchGrid(
                        groups: groups,
                        displayName: displayName(for:),
                        hasMore: pager.hasMore,
                        loading: pager.isLoading,
                        onOpenMulti: { pickedGroup = $0 },
                        loadMore: { pager.loadMore() }
                    )
                } else {
                    NumberedGrid(items: pager.items, numbered: false, hasMore: pager.hasMore, loading: pager.isLoading) { pager.loadMore() }
                }
            } else {
                NumberedGrid(items: pager.items, numbered: false, hasMore: pager.hasMore, loading: pager.isLoading) { pager.loadMore() }
            }
        }.padding(.vertical, 8)
    }

    @ViewBuilder private var suggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(suggestions, id: \.id) { item in
                NavigationLink(value: Route.series(item)) {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(STVTheme.tertiary)
                        Text(item.title).dsFont(15, relativeTo: .subheadline).foregroundStyle(STVTheme.text).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.left").font(.caption2).foregroundStyle(STVTheme.tertiary)
                    }
                    .padding(.horizontal, 16).frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(DSRowPress())
                if item.id != suggestions.last?.id { Hairline().padding(.leading, 42) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .dsCard(18)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func retriggerSearchIfNeeded() {
        if !submitted.isEmpty { run() }
        else if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !query.hasPrefix("@") { submit() }
    }

    private func smartSourceStrip(sources: [DramaSource]) -> some View {
        let pinned = gate.pinnedSearchSources.compactMap { raw in sources.first { $0.rawValue == raw } }
        let quickSingles: [DramaSource] = {
            var out = pinned
            if case .single(let cur) = scopeMode, !out.contains(cur) {
                out.insert(cur, at: 0)
            }
            for s in sources where out.count < 4 && !out.contains(s) {
                out.append(s)
            }
            return Array(out.prefix(5))
        }()
        let validFolders = gate.homeFolders.filter { f in
            gate.isFolderUnlocked(f) && sources.contains { f.sourceKeys.contains("site:" + $0.rawValue) }
        }

        return HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    scopePill(title: "全站并发", icon: "globe", active: scopeMode == .all) {
                        scopeMode = .all
                    }
                    ForEach(validFolders) { f in
                        let cnt = sources.filter { f.sourceKeys.contains("site:" + $0.rawValue) }.count
                        scopePill(title: "\(f.name) \(cnt)", icon: "folder.fill", active: scopeMode == .folder(f.id)) {
                            scopeMode = .folder(f.id)
                        }
                    }
                    ForEach(quickSingles, id: \.self) { s in
                        let starred = gate.isPinnedSearch(s)
                        scopePill(
                            title: (starred ? "★ " : "") + displayName(for: s),
                            icon: nil,
                            active: scopeMode == .single(s)
                        ) {
                            source = s
                            scopeMode = .single(s)
                        }
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
            }

            Button {
                DS.tick()
                showSourcePicker = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "scope")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(STVTheme.accent)
                    Text("指定(\(sources.count))")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(STVTheme.text)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(STVTheme.secondary)
                }
                .padding(.horizontal, 11).frame(height: 31)
                .ymControlSurface(Capsule(style: .continuous), floating: true)
            }
            .buttonStyle(PressScale())
            .padding(.trailing, 16)
        }
    }

    private func scopePill(title: String, icon: String?, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            DS.tick()
            withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { action() }
        } label: {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(active ? STVTheme.accent : STVTheme.secondary)
                }
                Text(title)
                    .font(.system(size: 12.5, weight: active ? .bold : .medium))
                    .foregroundStyle(active ? STVTheme.accent : STVTheme.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11).frame(height: 31)
            .background {
                if active {
                    Capsule().fill(STVTheme.accentSoft)
                        .overlay(Capsule().strokeBorder(STVTheme.accentLine, lineWidth: 1))
                } else {
                    Capsule().fill(STVTheme.glass)
                        .overlay(Capsule().strokeBorder(STVTheme.cardBorder, lineWidth: 0.8))
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func updateSuggestions(_ value: String) {
        suggestionTask?.cancel()
        suggestions = []
        let q = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard case .single(let activeSingle) = scopeMode else { return }
        guard submitted.isEmpty, !q.isEmpty, !q.hasPrefix("@"), let pid = activeSingle.pluginID, PluginRuntime.supportsCapability(pid, "suggestions") else { return }
        let currentSource = activeSingle
        suggestionTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let result = try? await JSVideoProvider(source: currentSource).suggestions(q)
            guard !Task.isCancelled,
                  query.trimmingCharacters(in: .whitespacesAndNewlines) == q,
                  submitted.isEmpty, scopeMode == .single(currentSource) else { return }
            suggestions = result ?? []
        }
    }

    private func pick(_ t: String) { query = t; submit() }
    private func submit() {
        var q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !gate.searchSources.isEmpty else { return }

        // Support `@片源名 剧名` inline syntax
        if q.hasPrefix("@"), let spaceIdx = q.firstIndex(of: " ") {
            let token = String(q[q.index(after: q.startIndex)..<spaceIdx])
            let rest = String(q[q.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty, !rest.isEmpty,
               let matched = gate.searchSources.first(where: { PinyinMatcher.matches(displayName(for: $0), rawId: $0.rawValue, query: token) }) {
                source = matched
                scopeMode = .single(matched)
                q = rest
                query = rest
            }
        }

        suggestionTask?.cancel(); suggestions = []
        searchFocused = false
        LibraryStore.shared.addSearch(q); submitted = q; run()
    }

    private func searchOneSource(_ src: DramaSource, keyword: String, page: Int, cursor: String?) async throws -> HGPage {
        if src.pluginID != nil {
            return try await JSVideoProvider(source: src).search(keyword, page: page, cursor: cursor)
        } else if let p = Sites.provider(src) {
            return try await p.search(keyword, page: page)
        }
        return HGPage(items: [], hasMore: false)
    }

    private func run() {
        let q = submitted; guard !q.isEmpty else { return }
        final class PageBox: @unchecked Sendable { var next = 1 }
        let pageBox = PageBox()

        switch scopeMode {
        case .single(let currentSource):
            pager.reset { prev, seen in
                let p = seen.isEmpty ? 1 : pageBox.next
                let res = try await searchOneSource(currentSource, keyword: q, page: p, cursor: seen.isEmpty ? nil : prev.nextCursor)
                pageBox.next = p + 1
                return res
            }

        case .folder(let fid):
            let folderKeys = Set(gate.homeFolders.first(where: { $0.id == fid })?.sourceKeys ?? [])
            let targets = gate.searchSources.filter { folderKeys.contains("site:" + $0.rawValue) }
            let effectiveTargets = targets.isEmpty ? Array(gate.searchSources.prefix(6)) : targets
            pager.reset { _, seen in
                let p = seen.isEmpty ? 1 : pageBox.next
                pageBox.next = p + 1
                return await searchConcurrent(sources: effectiveTargets, keyword: q, page: p)
            }

        case .all:
            let pinnedSet = Set(gate.pinnedSearchSources)
            let ordered = gate.searchSources.sorted { a, b in
                let pa = pinnedSet.contains(a.rawValue), pb = pinnedSet.contains(b.rawValue)
                if pa != pb { return pa }
                return false
            }
            let targets = Array(ordered.prefix(8))
            pager.reset { _, seen in
                let p = seen.isEmpty ? 1 : pageBox.next
                pageBox.next = p + 1
                return await searchConcurrent(sources: targets, keyword: q, page: p)
            }
        }
    }

    private func searchConcurrent(sources: [DramaSource], keyword: String, page: Int) async -> HGPage {
        await withTaskGroup(of: (Int, HGPage?).self) { group in
            for (idx, src) in sources.enumerated() {
                group.addTask {
                    let res = try? await self.searchOneSource(src, keyword: keyword, page: page, cursor: nil)
                    return (idx, res)
                }
            }
            var buckets: [(Int, HGPage)] = []
            for await (idx, pageRes) in group {
                if let pageRes, !pageRes.items.isEmpty {
                    buckets.append((idx, pageRes))
                }
            }
            buckets.sort { $0.0 < $1.0 }
            var merged: [HGSeries] = []
            var seen = Set<String>()
            var anyMore = false
            for (_, b) in buckets {
                if b.hasMore { anyMore = true }
                for item in b.items where seen.insert(item.id).inserted {
                    merged.append(item)
                }
            }
            return HGPage(items: merged, hasMore: anyMore && !merged.isEmpty)
        }
    }
    private func loadHot() async {
        let vodCandidates = PluginStore.shared.visiblePlugins.filter { $0.enabled && [.video, .shortdrama].contains($0.manifest.type) }
        let candidates = !vodCandidates.isEmpty ? vodCandidates : PluginStore.shared.visiblePlugins.filter {
            $0.enabled && $0.manifest.type == .live && (PluginRuntime.supportsCapability($0.id, "home") || PluginRuntime.supportsCapability($0.id, "category"))
        }
        let chosen = candidates.first(where: { !$0.manifest.adult && ($0.cachedCategories.contains(where: { $0.id.contains("hot_search") || $0.isRank }) || PluginRuntime.supportsCapability($0.id, "peopleRank")) })
            ?? candidates.first(where: { !$0.manifest.adult })
            ?? candidates.first
        guard let firstPlugin = chosen else {
            hot = []; hotError = nil; return
        }
        let prov = JSVideoProvider(source: .plugin(firstPlugin.id))
        do {
            var cats = PluginStore.shared.plugin(firstPlugin.id)?.cachedCategories ?? []
            var homePage: HGPage?
            if cats.isEmpty {
                homePage = try? await prov.list(SiteCategory(id: JSVideoProvider.homeID, title: "推荐", path: JSVideoProvider.homeID), page: 1)
                cats = PluginStore.shared.plugin(firstPlugin.id)?.cachedCategories ?? []
            }
            let hotCat = cats.first(where: { $0.id.contains("hot_search") })
                ?? cats.first(where: \.isRank)
            if let hotCat {
                let sc = SiteCategory(id: hotCat.id, title: hotCat.name, path: hotCat.id, isRank: hotCat.isRank, group: hotCat.group)
                let p1 = try await prov.listBoard(sc, prev: HGPage(items: [], hasMore: true, nextOffset: 0), seenIds: [])
                var all = p1.items
                if all.count < 23 && p1.hasMore {
                    if let p2 = try? await prov.listBoard(sc, prev: p1, seenIds: all.map(\.seriesId)) {
                        var seen = Set(all.map(\.id))
                        all += p2.items.filter { seen.insert($0.id).inserted }
                    }
                }
                hot = Array(all.prefix(23)); hotError = nil
            } else {
                let p = if let homePage, !homePage.items.isEmpty { homePage }
                        else { try await prov.list(SiteCategory(id: JSVideoProvider.homeID, title: "推荐", path: JSVideoProvider.homeID), page: 1) }
                hot = Array(p.items.prefix(23)); hotError = nil
            }
        } catch { hotError = error }
    }
}

/// Own view: the library also publishes playback progress, which is no business of the search page.
private struct SearchHistorySection: View {
    @Binding var editing: Bool
    let pick: (String) -> Void
    @ObservedObject private var library = LibraryStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        if !library.searchHistory.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "历史搜索") {
                    HStack(spacing: 18) {
                        if editing {
                            Button("全部删除") { library.clearSearch(); editing = false }.foregroundStyle(DSTone.danger)
                            Button("完成") { withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { editing = false } }.foregroundStyle(STVTheme.accent)
                        } else {
                            Button { withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { editing = true } } label: {
                                Image(systemName: "trash").foregroundStyle(STVTheme.secondary).contentShape(Rectangle().inset(by: -12))
                            }
                            .accessibilityLabel("编辑历史搜索")
                        }
                    }
                    .font(.system(size: 14, weight: .medium))
                    .buttonStyle(PressScale())
                }
                ChipFlow(items: library.searchHistory, onRemove: editing ? { t in withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { library.removeSearch(t) } } : nil) { t in
                    if editing { withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { library.removeSearch(t) } } else { pick(t) }
                }
            }
        }
    }
}

struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return state }
}

private struct GroupedSearchGrid: View {
    let groups: [SearchResultGroup]
    let displayName: (DramaSource) -> String
    var hasMore = false
    var loading = false
    let onOpenMulti: (SearchResultGroup) -> Void
    var loadMore: () -> Void = {}
    @Environment(\.layoutMetrics) private var layout
    @Environment(\.zoomNS) private var ns

    private var landscape: Bool { groups.first?.primary.isLandscapeCover ?? false }
    private var cols: [GridItem] { landscape ? layout.wideGridItems(spacing: 10) : layout.posterGridItems(spacing: 10) }

    var body: some View {
        let trigger = groups.dropLast(max(0, min(groups.count - 1, cols.count * 3))).last?.id
        LazyVGrid(columns: cols, spacing: 16) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { i, g in
                Group {
                    if g.sourceCount > 1 {
                        Button {
                            DS.tick()
                            onOpenMulti(g)
                        } label: {
                            cardBody(for: g)
                        }
                        .buttonStyle(PressScale(scale: 0.97))
                    } else {
                        NavigationLink(value: Route.series(g.primary)) {
                            cardBody(for: g)
                        }
                        .buttonStyle(PressScale(scale: 0.97))
                    }
                }
                .onAppear { if hasMore, !loading, g.id == trigger || i == groups.count - 1 { loadMore() } }
            }
            if loading {
                ForEach(0..<cols.count, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 6) {
                        ShimmerBlock().aspectRatio(landscape ? 16/10 : 3/4, contentMode: .fit)
                        ShimmerBlock(corner: 5).frame(height: 12)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        if !hasMore && !loading && !groups.isEmpty {
            Text("没有更多了").font(.caption).foregroundStyle(STVTheme.tertiary).frame(maxWidth: .infinity).padding()
        }
    }

    private func cardBody(for g: SearchResultGroup) -> some View {
        let series = g.primary
        return VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(series.isLandscapeCover ? 16/10 : 3/4, contentMode: .fit)
                .overlay { CoverView(url: series.cover, corner: 0, maxPixelSize: series.isLandscapeCover ? CoverPixels.wide : CoverPixels.poster) }
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom).allowsHitTesting(false)
                }
                .overlay(alignment: .topLeading) {
                    if g.sourceCount > 1 {
                        HStack(spacing: 3) {
                            Image(systemName: "square.stack.3d.up.fill").font(.system(size: 9, weight: .bold))
                            Text("\(g.sourceCount) 源").font(.system(size: 10.5, weight: .bold))
                        }
                        .foregroundStyle(STVTheme.onAccent)
                        .padding(.horizontal, 6.5).padding(.vertical, 3)
                        .background(STVTheme.accent, in: Capsule())
                        .padding(6)
                    } else {
                        Text(displayName(series.source))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 2.5)
                            .background(.black.opacity(0.58), in: Capsule())
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    let m = Fmt.meta(series)
                    if !m.isEmpty {
                        Text(m).font(.caption2).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 4)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .zoomSource(series.id, ns)
            Text(series.title).font(.subheadline.weight(.medium)).foregroundStyle(STVTheme.text).lineLimit(series.isLandscapeCover ? 2 : 1)
                .multilineTextAlignment(.leading)
        }
        .contentShape(Rectangle())
    }
}

private struct SearchGroupSourcesSheet: View {
    let group: SearchResultGroup
    let displayName: (DramaSource) -> String
    let onSelect: (HGSeries) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(group.items) { item in
                        Button {
                            DS.tick()
                            onSelect(item)
                        } label: {
                            HStack(spacing: 12) {
                                CoverView(url: item.cover, corner: 8, maxPixelSize: CoverPixels.thumb)
                                    .frame(width: 48, height: 64)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(displayName(item.source))
                                            .font(.system(size: 11.5, weight: .bold))
                                            .foregroundStyle(STVTheme.accent)
                                            .padding(.horizontal, 7).padding(.vertical, 2.5)
                                            .background(STVTheme.accentSoft, in: Capsule())
                                        if let sub = item.subtitle, !sub.isEmpty {
                                            Text(sub)
                                                .font(.system(size: 11.5, weight: .medium))
                                                .foregroundStyle(STVTheme.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Text(item.title)
                                        .dsFont(14.5, .semibold, relativeTo: .subheadline)
                                        .foregroundStyle(STVTheme.text)
                                        .lineLimit(1)
                                    let meta = Fmt.meta(item)
                                    if !meta.isEmpty {
                                        Text(meta)
                                            .dsFont(12, relativeTo: .caption)
                                            .foregroundStyle(STVTheme.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(STVTheme.tertiary)
                            }
                            .padding(10)
                            .background(STVTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(STVTheme.cardBorder, lineWidth: 0.7))
                        }
                        .buttonStyle(PressScale(scale: 0.99))
                    }
                }
                .padding(16)
            }
            .background(STVTheme.bg.ignoresSafeArea())
            .navigationTitle("\(group.primary.title)（\(group.sourceCount) 源）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct SearchSourcePickerSheet: View {
    let sources: [DramaSource]
    let folders: [HomeFolder]
    let activeScope: SearchScopeMode
    let displayName: (DramaSource) -> String
    let onSelectScope: (SearchScopeMode) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var gate = SourceGate.shared
    @ObservedObject private var pluginStore = PluginStore.shared
    @State private var filterText = ""
    @State private var categoryFilter = "全部"

    private func categoryName(for s: DramaSource) -> String {
        if let pid = s.pluginID, let p = pluginStore.plugin(pid) {
            switch p.manifest.type {
            case .shortdrama: return "短剧"
            case .live: return "直播"
            default: return "长视频"
            }
        }
        return "内置"
    }

    private var filteredSources: [DramaSource] {
        sources.filter { s in
            if categoryFilter != "全部" && categoryName(for: s) != categoryFilter { return false }
            return PinyinMatcher.matches(displayName(s), rawId: s.rawValue, query: filterText)
        }
    }

    var body: some View {
        DSSheet("指定片源搜索", subtitle: "支持中文或拼音首字母秒筛（如 dd / lz）· 点 ★ 固定到前排") {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    DSTextField("输入片源名或拼音首字母秒筛…", text: $filterText, icon: "magnifyingglass")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(["全部", "短剧", "长视频", "直播"], id: \.self) { cat in
                                let on = categoryFilter == cat
                                Button {
                                    DS.tick()
                                    categoryFilter = cat
                                } label: {
                                    Text(cat)
                                        .font(.system(size: 12.5, weight: on ? .bold : .medium))
                                        .foregroundStyle(on ? STVTheme.onAccent : STVTheme.secondary)
                                        .padding(.horizontal, 12).frame(height: 29)
                                        .background(on ? STVTheme.accent : STVTheme.glass, in: Capsule())
                                }
                                .buttonStyle(PressScale())
                            }
                        }
                    }

                    if filterText.isEmpty && categoryFilter == "全部" {
                        HStack(spacing: 8) {
                            Button {
                                DS.tick()
                                onSelectScope(.all)
                                dismiss()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "globe")
                                    Text("全站智能并发搜（前 8 源）")
                                        .font(.system(size: 13.5, weight: .semibold))
                                    Spacer()
                                    if activeScope == .all {
                                        Image(systemName: "checkmark").foregroundStyle(STVTheme.accent)
                                    }
                                }
                                .foregroundStyle(activeScope == .all ? STVTheme.accent : STVTheme.text)
                                .padding(.horizontal, 14).frame(minHeight: 42)
                                .background(activeScope == .all ? STVTheme.accentSoft : STVTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(PressScale(scale: 0.99))
                        }

                        if !folders.isEmpty {
                            VStack(alignment: .leading, spacing: 7) {
                                Text("按顶栏文件夹范围搜")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(STVTheme.secondary)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(folders.filter { gate.isFolderUnlocked($0) }) { f in
                                            let on = activeScope == .folder(f.id)
                                            Button {
                                                DS.tick()
                                                onSelectScope(.folder(f.id))
                                                dismiss()
                                            } label: {
                                                HStack(spacing: 5) {
                                                    Image(systemName: "folder.fill")
                                                        .font(.system(size: 12))
                                                        .foregroundStyle(STVTheme.accent)
                                                    Text("\(f.name)（\(f.sourceKeys.count)）")
                                                        .font(.system(size: 13, weight: .semibold))
                                                        .foregroundStyle(on ? STVTheme.accent : STVTheme.text)
                                                }
                                                .padding(.horizontal, 12).frame(height: 34)
                                                .background(on ? STVTheme.accentSoft : STVTheme.glass, in: Capsule())
                                            }
                                            .buttonStyle(PressScale())
                                        }
                                    }
                                }
                            }
                        }
                    }

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach(filteredSources, id: \.self) { s in
                            let on = activeScope == .single(s)
                            let starred = gate.isPinnedSearch(s)
                            HStack(spacing: 6) {
                                Button {
                                    DS.tick()
                                    onSelectScope(.single(s))
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(displayName(s))
                                            .font(.system(size: 14, weight: on ? .bold : .medium))
                                            .foregroundStyle(on ? STVTheme.accent : STVTheme.text)
                                            .lineLimit(1)
                                        Text(categoryName(for: s))
                                            .font(.system(size: 11))
                                            .foregroundStyle(STVTheme.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    DS.tick()
                                    gate.togglePinnedSearch(s)
                                } label: {
                                    Image(systemName: starred ? "star.fill" : "star")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(starred ? STVTheme.accent : STVTheme.tertiary)
                                        .frame(width: 28, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background(on ? STVTheme.accentSoft : STVTheme.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .strokeBorder(on ? STVTheme.accentLine : STVTheme.cardBorder, lineWidth: 0.9)
                            )
                        }
                    }
                }
                .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 26)
            }
        }
        .dsSheetChrome([.medium, .large])
    }
}
