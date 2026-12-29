import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Non-scrolling text view: renders a page exactly as TextKit paginated it (and sizes itself in scroll mode).
struct NovelTextView: UIViewRepresentable {
    var text: NSAttributedString

    final class Coordinator { var shown: NSAttributedString? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        // TextKit 1 sizes CJK chapters synchronously so scroll mode never collapses or drifts on jump.
        let v = UITextView(usingTextLayoutManager: false)
        v.isEditable = false
        v.isSelectable = false
        v.isScrollEnabled = false
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.textContainerInset = .zero
        v.textContainer.lineFragmentPadding = 0
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        // Identity first: comparing two whole chapters attribute by attribute on every scroll update is not free.
        guard context.coordinator.shown !== text else { return }
        context.coordinator.shown = text
        v.attributedText = text
        v.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let w = max(1, proposal.width ?? 320)
        if let h = proposal.height, h.isFinite, h > 0 { return CGSize(width: w, height: h) }
        if context.coordinator.shown !== text {
            context.coordinator.shown = text
            uiView.attributedText = text
        }
        let fit = ceil(uiView.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height)
        return CGSize(width: w, height: max(24, fit))
    }
}

// MARK: - Shelf

/// 小说 tab: unified STVTheme shelf — one atmospheric continue hero, borderless quick strip, open 3-column grid.
struct NovelHomeView: View {
    var embedded = false
    @ObservedObject private var store = NovelStore.shared
    private enum ShelfFilter: String, CaseIterable { case all = "全部", reading = "在读", local = "本地" }

    @State private var filter: ShelfFilter = .all
    /// 插件书架分组（`groupName`）；nil = 全部。
    @State private var shelfGroup: String? = nil
    @State private var importing = false
    @State private var busy = false
    @State private var errors: [String] = []
    private struct MediaLaunch: Identifiable {
        let id = UUID()
        let book: NovelBook
        let source: LegadoSource
    }

    @State private var reading: NovelBook?
    @State private var mediaLaunch: MediaLaunch?
    @State private var detailBook: NovelBook?
    @State private var deleting: NovelBook?
    @State private var editingShelf = false
    @State private var selectedBookIDs: Set<String> = []
    @State private var confirmBatchDelete = false
    @State private var searching = false
    @State private var managing = false
    @State private var exploring = false
    @State private var importSheet = false
    @ObservedObject private var pluginStore = PluginStore.shared

    @Environment(\.layoutMetrics) private var layout
    private var cols: [GridItem] { layout.posterGridItems(spacing: 12, alignment: .top) }

    private func filtered(_ shelf: [NovelBook]) -> [NovelBook] {
        let validGroup = shelfGroup.flatMap { g in store.shelfGroups.contains { $0.name == g } ? g : nil }
        let grouped = validGroup.map { g in
            shelf.filter { (($0.pluginGroup?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "书架") == g }
        } ?? shelf
        return switch filter {
        case .all: grouped
        case .reading: grouped.filter { store.fraction($0) != nil }
        case .local: grouped.filter { !$0.isWeb }
        }
    }

    var body: some View {
        // Sorted once per render; the shelf used to be re-sorted by every sub-view that mentioned it.
        let shelf = store.shelf, books = filtered(shelf)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let b = shelf.first(where: { store.fraction($0) != nil }) ?? shelf.first {
                    continueHero(b).padding(.top, 8).transition(.opacity)
                }
                quickStrip.padding(.top, 18)
                shelfHeader.padding(.top, 18)
                if store.shelfGroups.count > 1 && !editingShelf { shelfGroupBar.padding(.top, 10) }
                if shelf.isEmpty {
                    DSEmptyState("书架是空的", systemImage: "books.vertical", message: "「导入」本地 TXT / EPUB，或通过插件/书源在「搜书」「排行榜」找书。", actionTitle: "导入") { importSheet = true }
                } else if books.isEmpty {
                    DSEmptyState(filter == .local ? "暂无本地书籍" : "暂无阅读记录", systemImage: "books.vertical",
                                 message: filter == .local ? "点击上方「导入」选择本地 TXT / EPUB 文件。" : "打开书架里的任意书籍开始阅读，进度会自动同步到这里。")
                } else {
                    LazyVGrid(columns: cols, spacing: 18) {
                        ForEach(books) { b in
                            Button {
                                if editingShelf {
                                    DS.tick()
                                    if selectedBookIDs.contains(b.id) { selectedBookIDs.remove(b.id) } else { selectedBookIDs.insert(b.id) }
                                } else if b.isWeb {
                                    detailBook = b
                                } else {
                                    reading = b
                                }
                            } label: { bookCell(b) }
                                .buttonStyle(PressScale(scale: 0.97))
                                .contextMenu { Button("删除", systemImage: "trash", role: .destructive) { deleting = b } }
                                .accessibilityIdentifier("novel.book.\(b.title)")
                        }
                    }
                    .padding(.horizontal, 16).padding(.top, 14)
                }
            }
            .padding(.bottom, 108)
            .compatScrollContent()
        }
        .scrollIndicators(.hidden)
        .overlay(alignment: .bottom) { editBar(books) }
        .homePageInset()
        .dsDialog("部分文件导入失败", isPresented: Binding(get: { !errors.isEmpty }, set: { if !$0 { errors = [] } }), message: errors.joined(separator: "\n")) {
            [.primary("好")]
        }
        .dsConfirm("从书架删除「\(deleting?.title ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                   message: "会同时删除阅读进度和本机保存的文件。", confirm: "删除") {
            if let b = deleting { withAnimation(DS.panel) { store.remove(b) } }
            deleting = nil
        }
        .dsConfirm("从书架删除所选的 \(selectedBookIDs.count) 本书？", isPresented: $confirmBatchDelete, message: "会同时删除阅读进度和本机保存的文件。", confirm: "删除") {
            let ids = selectedBookIDs
            withAnimation(DS.panel) {
                for b in store.books where ids.contains(b.id) { store.remove(b) }
                selectedBookIDs = []
                editingShelf = false
            }
        }
        .fullScreenCover(item: $reading) { b in NovelReaderView(book: store.book(b.id) ?? b) }
        .fullScreenCover(item: $mediaLaunch) { launch in
            NovelMediaPlayer(shelfBook: store.book(launch.book.id) ?? launch.book, source: launch.source)
        }
        .fullScreenCover(item: $detailBook) { book in
            if let source = book.sourceURL, let url = book.bookURL {
                if let pluginID = PluginNovelSource.pluginID(from: source) {
                    NavigationStack {
                        PluginNovelDetailView(
                            pluginID: pluginID,
                            item: PluginNovelItem(id: url, title: book.title, author: book.author ?? "", cover: book.coverURL ?? "")
                        )
                    }
                } else {
                    NavigationStack {
                        NovelWebDetailView(items: [LegadoSearchItem(name: book.title, author: book.author ?? "", kind: "", intro: "", cover: book.coverURL ?? "", latest: "", bookURL: url, sourceURL: source, sourceName: LegadoSourceStore.shared.source(source)?.bookSourceName ?? "当前书源")])
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $searching) { NovelSearchView() }
        .fullScreenCover(isPresented: $managing) { NovelSourcesView() }
        .fullScreenCover(isPresented: $exploring) { NovelExploreView() }
        .sheet(isPresented: $importSheet) {
            NovelImportSheet()
        }
        .task {
            seedFixtureIfNeeded()
            #if DEBUG
            switch ProcessInfo.processInfo.environment["STV_NOVEL_PAGE"] {
            case "search": searching = true
            case "rank": exploring = true
            case "sources": managing = true
            case "import": importSheet = true
            default: break
            }
            #endif
        }
    }

    /// Floating glass bar while managing the shelf (select all / delete).
    @ViewBuilder private func editBar(_ books: [NovelBook]) -> some View {
        ZStack {
            if editingShelf && !books.isEmpty {
                let allSelected = books.allSatisfy { selectedBookIDs.contains($0.id) }
                HStack(spacing: 8) {
                    Button { selectedBookIDs = allSelected ? [] : Set(books.map(\.id)) } label: {
                        Text(allSelected ? "取消全选" : "全选 (\(books.count))").font(.system(size: 15, weight: .medium)).foregroundStyle(STVTheme.text)
                            .frame(maxWidth: .infinity, minHeight: 46).contentShape(Capsule())
                    }
                    .buttonStyle(PressScale())
                    Button { confirmBatchDelete = true } label: {
                        Text(selectedBookIDs.isEmpty ? "点击书籍勾选" : "删除所选 (\(selectedBookIDs.count))").font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(selectedBookIDs.isEmpty ? STVTheme.tertiary : DSTone.danger)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(Capsule().fill(selectedBookIDs.isEmpty ? Color.clear : DSTone.dangerSoft))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressScale())
                    .disabled(selectedBookIDs.isEmpty)
                }
                .padding(6)
                .dsBar(30)
                .padding(.horizontal, 20).padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(DS.panel, value: editingShelf)
    }

    private func continueHero(_ b: NovelBook) -> some View {
        let f = store.fraction(b)
        let pct = f.map { Int(($0 * 100).rounded()) }
        let p = store.progress[b.id]
        let chapterTitle: String = {
            if let p, b.chapters.indices.contains(p.chapter) { return b.chapters[p.chapter].title }
            return [b.author, b.isWeb ? "书源" : b.format.uppercased()].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }()
        let remaining: Int = {
            if let p, b.chapters.count > 0 { return max(0, b.chapters.count - p.chapter - 1) }
            return b.chapters.count
        }()
        let colors = GeneratedBookCover.clothColors(b.title)
        let sourceType = b.resolvedBookSourceType
        let eyebrowTitle: String = switch sourceType {
        case 1: pct.map { "最近在听 · \($0)%" } ?? "开始收听"
        case 4: pct.map { "最近在看 · \($0)%" } ?? "开始观看"
        default: pct.map { "最近在读 · \($0)%" } ?? "开始阅读"
        }
        let actionTitle: String = switch sourceType {
        case 1: f == nil ? "开始收听" : "继续收听"
        case 4: f == nil ? "开始观看" : "继续观看"
        default: f == nil ? "开始阅读" : "继续阅读"
        }

        return HStack(spacing: 15) {
            NovelCover(book: b, corner: 9).frame(width: 82, height: 82 / 0.71)
            VStack(alignment: .leading, spacing: 0) {
                Text(eyebrowTitle)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(Color(red: 0.949, green: 0.710, blue: 0.361))
                Text(b.title)
                    .font(.system(size: 19, weight: .heavy))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.top, 4)
                if !chapterTitle.isEmpty {
                    Text(chapterTitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.white.opacity(0.74))
                        .lineLimit(1)
                        .padding(.top, 3)
                }
                HStack(spacing: 8) {
                    DSProgressBar(value: f ?? 0, track: .white.opacity(0.20), tint: Color(red: 0.541, green: 0.706, blue: 1.0))
                    Text(pct != nil && remaining > 0 ? "余 \(remaining) 章" : "共 \(b.chapters.count) 章")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.70))
                }
                .padding(.top, 10)
                Button {
                    switch b.continueTarget {
                    case .reader:
                        reading = b
                    case let .media(source):
                        mediaLaunch = MediaLaunch(book: b, source: source)
                    case .detail:
                        detailBook = b
                    }
                } label: {
                    PillButtonLabel(title: actionTitle, icon: "play.fill", tone: .white, small: true)
                }
                .buttonStyle(PressScale())
                .padding(.top, 12)
                .accessibilityIdentifier("novel.continue")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .background {
            ZStack {
                LinearGradient(colors: [colors.0, colors.1, Color(red: 0.07, green: 0.09, blue: 0.13)], startPoint: .topLeading, endPoint: .bottomTrailing)
                if let art = b.artURL { CoverBackdrop(url: art).opacity(0.65) }
                LinearGradient(
                    stops: [
                        .init(color: Color(red: 0.067, green: 0.09, blue: 0.14).opacity(0.45), location: 0),
                        .init(color: Color(red: 0.067, green: 0.09, blue: 0.14).opacity(0.74), location: 0.55),
                        .init(color: Color(red: 0.055, green: 0.07, blue: 0.11).opacity(0.88), location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        .background { RoundedRectangle(cornerRadius: 22, style: .continuous).fill(colors.1.shadow(.drop(color: STVTheme.barShadow, radius: 14, y: 10))).padding(1) }
        .padding(.horizontal, 16)
    }

    private var quickStrip: some View {
        HStack(spacing: 0) {
            quickOpen("搜书", "magnifyingglass", id: "novel.search") { searching = true }
            quickOpen("排行榜", "chart.bar.fill", id: "novel.rank") { exploring = true }
            quickOpen("书源", "books.vertical", id: "novel.sources") { managing = true }
            quickOpen("导入", "square.and.arrow.down", id: "novel.import") { importSheet = true }
        }
        .padding(.horizontal, 16)
    }

    private func quickOpen(_ title: String, _ icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(STVTheme.accent)
                    .frame(width: 52, height: 52)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(STVTheme.accentSoft))
                Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(STVTheme.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.95))
        .accessibilityIdentifier(id)
    }

    /// 插件书架分组：「全部」+ 各分组（「书架」为未分组本地/书源书，其余为插件 `groupName`）。
    private var shelfGroupBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    DS.tick()
                    withAnimation(DS.select) { shelfGroup = nil }
                } label: { Text("全部") }
                    .buttonStyle(ToneChipStyle(on: shelfGroup == nil, small: true))
                    .accessibilityIdentifier("novel.group.all")
                ForEach(store.shelfGroups, id: \.name) { group in
                    let on = shelfGroup == group.name
                    Button {
                        DS.tick()
                        withAnimation(DS.select) {
                            shelfGroup = on ? nil : group.name
                        }
                    } label: { Text("\(group.name) \(group.books.count)") }
                        .buttonStyle(ToneChipStyle(on: on, small: true))
                        .accessibilityIdentifier("novel.group.\(group.name)")
                }
            }
            .padding(.horizontal, 16)
        }
        .compatScrollBounceBasedOnSize(axes: .horizontal)
        .mask(FadeMask())
    }

    private var shelfHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("我的书架").dsFont(19, .bold, relativeTo: .title3).foregroundStyle(STVTheme.text)
            if !store.books.isEmpty {
                Text("\(store.books.count) 本").font(.system(size: 13)).foregroundStyle(STVTheme.tertiary)
            }
            Spacer(minLength: 0)
            if busy {
                DSSpinner(size: 16)
            } else if !store.books.isEmpty {
                HStack(spacing: 4) {
                    if !editingShelf {
                        ForEach(ShelfFilter.allCases, id: \.self) { f in
                            let on = f == filter
                            Button { DS.tick(); withAnimation(DS.select) { filter = f } } label: {
                                Text(f.rawValue)
                                    .font(.system(size: 12, weight: on ? .semibold : .regular))
                                    .foregroundStyle(on ? STVTheme.accent : STVTheme.secondary)
                                    .padding(.horizontal, 9).frame(height: 26)
                                    .background(Capsule().fill(on ? STVTheme.accentSoft : .clear))
                                    .contentShape(Capsule().inset(by: -8))
                            }
                            .buttonStyle(PressScale())
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    Button {
                        withAnimation(DS.select) {
                            editingShelf.toggle()
                            if !editingShelf { selectedBookIDs = [] }
                        }
                    } label: {
                        Text(editingShelf ? "完成" : "管理")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(editingShelf ? STVTheme.accent : STVTheme.text)
                            .padding(.horizontal, 10).frame(height: 26)
                            .background(Capsule().fill(editingShelf ? STVTheme.accentSoft : STVTheme.glass))
                            .contentShape(Capsule().inset(by: -8))
                    }
                    .buttonStyle(PressScale())
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private func bookCell(_ b: NovelBook) -> some View {
        let f = store.fraction(b)
        let badge = b.isWeb ? nil : b.format.uppercased()
        let stat: String = {
            if let f {
                let p = Int((f * 100).rounded())
                return b.isWeb ? "已读 \(p)%" : "本地 · \(p)%"
            }
            if !b.isWeb { return "本地 · 未读" }
            return b.chapters.isEmpty ? "未读" : "未读 · \(b.chapters.count) 章"
        }()
        return VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                NovelCover(book: b, corner: 9, badge: badge, progress: f).aspectRatio(0.71, contentMode: .fit)
                if editingShelf {
                    let checked = selectedBookIDs.contains(b.id)
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(checked ? STVTheme.accent : .white)
                        .background(Circle().fill(checked ? .white : Color.black.opacity(0.45)))
                        .padding(6)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            Text(b.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(STVTheme.text).lineLimit(1).padding(.top, 8)
            Text(stat).font(.system(size: 11.5)).foregroundStyle(STVTheme.tertiary).lineLimit(1).padding(.top, 2)
        }
        .contentShape(Rectangle())
    }

    /// UI tests: `STV_NOVEL_SEED=/abs/file.txt` imports that file once into an empty shelf;
    /// `STV_LEGADO_FIXTURE=/abs/dir` serves a fake book site from `routes.json` and imports its `sources.json`.
    private func seedFixtureIfNeeded() {
        #if DEBUG
        if let f = ProcessInfo.processInfo.environment["STV_LEGADO_IMPORT"], let d = FileManager.default.contents(atPath: f),
        let list = try? LegadoSourceStore.parse(d) {
            LegadoSourceStore.shared.remove(Set(LegadoSourceStore.shared.sources.map(\.id)))
            LegadoSourceStore.shared.add(list)
        }
        let preview = ProcessInfo.processInfo.environment["STV_UI_PREVIEW"] == "1"
        let requested = preview ? Bundle.main.resourceURL?.appendingPathComponent("ui_novel_preview").path : ProcessInfo.processInfo.environment["STV_LEGADO_FIXTURE"]
        let fixtureDir = requested.map { FileManager.default.fileExists(atPath: $0) ? $0 : (Bundle.main.resourceURL?.appendingPathComponent("ui_legado").path ?? $0) }
        if let dir = fixtureDir, !dir.isEmpty,
        let rd = FileManager.default.contents(atPath: dir + "/routes.json"),
        let routes = (try? JSONSerialization.jsonObject(with: rd)) as? [String: String] {
            LegadoHTTP.transport = { req in
                let u = req.url!.absoluteString
                guard let f = routes[u], let d = FileManager.default.contents(atPath: dir + "/" + f) else {
                    return (Data(), HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                }
                Thread.sleep(forTimeInterval: 0.2)
                return (d, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html; charset=utf-8"])!)
            }
            if ProcessInfo.processInfo.environment["STV_LEGADO_FIXTURE_IMPORT"] != "0",
            let sd = FileManager.default.contents(atPath: dir + "/sources.json"), let list = try? LegadoSourceStore.parse(sd) {
                LegadoSourceStore.shared.remove(Set(LegadoSourceStore.shared.sources.map(\.id)))
                LegadoSourceStore.shared.add(list)
            }
        }
        if preview {
            LegadoSourceState.setLoginInfo("https://a.source.invalid", ["离线合成状态": "界面验收"])
        }
        let requestedBook = ProcessInfo.processInfo.environment["STV_NOVEL_SEED"]
        let seedPath = requestedBook.map { FileManager.default.fileExists(atPath: $0) ? $0 : (Bundle.main.url(forResource: "novel_sample_gbk", withExtension: "txt")?.path ?? $0) }
        guard let p = seedPath, !p.isEmpty,
        let data = FileManager.default.contents(atPath: p),
        let parsed = try? NovelImport.parse(data, fileName: (p as NSString).lastPathComponent),
        !store.books.contains(where: { $0.title == parsed.title }) else { return }
        try? store.add(parsed, format: (p as NSString).pathExtension)
        #endif
    }
}

/// Physical book spine highlight + crease + inner rim shared by shelf, search, detail and rank covers.
struct BookSpineOverlay: View {
    var corner: CGFloat = 9
    var body: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.24), location: 0),
                    .init(color: .white.opacity(0.06), location: 0.03),
                    .init(color: .black.opacity(0.24), location: 0.055),
                    .init(color: .white.opacity(0.10), location: 0.075),
                    .init(color: .clear, location: 0.12),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6)
        }
        .allowsHitTesting(false)
    }
}

extension NovelBook {
    /// Cover address for the shared image pipeline (local file of an import, or the source's remote cover).
    var artURL: String? {
        if hasCover { return NovelStore.coverURL(id).absoluteString }
        guard let u = coverURL, !u.isEmpty else { return nil }
        return u
    }
}

/// Book cover art: cached + downsampled like every other cover, over the generated cloth cover.
struct BookArt: View {
    let url: String?
    let title: String
    var author: String? = nil
    var maxPixelSize = CoverPixels.poster
    var body: some View {
        if let url, !url.isEmpty {
            CoverImage(url: url, maxPixelSize: maxPixelSize) { _ in GeneratedBookCover(title: title, author: author) }
        } else {
            GeneratedBookCover(title: title, author: author)
        }
    }
}

/// Cover shadow drawn by a plain shape: a `.shadow` on the composited cover (art + spine + badge) was an offscreen pass per
/// cell per frame.
struct BookShadow: ViewModifier {
    let corner: CGFloat
    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(Color.black.opacity(0.9).shadow(.drop(color: .black.opacity(0.22), radius: 7, y: 4)))
                .padding(1)
        }
    }
}

struct NovelCover: View {
    let book: NovelBook
    var corner: CGFloat = 9
    var badge: String? = nil
    var progress: Double? = nil

    var body: some View {
        Color.clear
            .overlay { BookArt(url: book.artURL, title: book.title, author: book.author) }
            .overlay { BookSpineOverlay(corner: corner) }
            .overlay(alignment: .topTrailing) {
                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .frame(height: 17)
                        .background(Color.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .padding(5)
                }
            }
            .overlay(alignment: .bottom) {
                if let progress {
                    Color.black.opacity(0.36)
                        .overlay { Color(red: 0.541, green: 0.706, blue: 1.0).scaleEffect(x: min(max(progress, 0.02), 1), y: 1, anchor: .leading) }
                        .frame(height: 3)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .modifier(BookShadow(corner: corner))
    }
}

/// Clothbound editorial fallback cover (GeneratedBookCover v2) synced with Android's clothPalettes.
struct GeneratedBookCover: View {
    let title: String
    var author: String? = nil

    private static let palettes: [(UInt32, UInt32)] = [
        (0x29394F, 0x131C29),
        (0x3A2C46, 0x1B1424),
        (0x233B46, 0x0F1E24),
        (0x3A302B, 0x1D1714),
        (0x283E35, 0x12201A),
        (0x472C33, 0x221217),
        (0x2F3744, 0x161B23),
        (0x3F3626, 0x1F1A11),
    ]

    /// Java `String.hashCode`, so a title gets the same cloth tone as on Android.
    static func clothColors(_ title: String) -> (Color, Color) {
        var h: Int32 = 0
        for u in title.utf16 { h = h &* 31 &+ Int32(u) }
        let p = palettes[Int(((h % Int32(palettes.count)) + Int32(palettes.count)) % Int32(palettes.count))]
        return (Color(hex: p.0), Color(hex: p.1))
    }

    var body: some View {
        GeometryReader { g in
            let w = max(g.size.width, 1), h = max(g.size.height, 1), small = w < 74
            let inset: CGFloat = small ? 5 : 7
            let leftInset: CGFloat = small ? 8 : 11
            let c = Self.clothColors(title)
            ZStack(alignment: .top) {
                LinearGradient(colors: [c.0, c.1], startPoint: .topLeading, endPoint: .bottom)
                RadialGradient(
                    stops: [.init(color: Color(red: 0.86, green: 0.91, blue: 0.98).opacity(0.14), location: 0), .init(color: .clear, location: 0.65)],
                    center: UnitPoint(x: 0.8, y: 0.16),
                    startRadius: 0,
                    endRadius: w * 0.9
                )
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(Color(red: 0.93, green: 0.95, blue: 0.98).opacity(0.24), lineWidth: 0.75)
                    .padding(.top, inset).padding(.bottom, inset).padding(.leading, leftInset).padding(.trailing, inset)
                Text(title)
                    .font(.custom("STSongti-SC-Bold", size: small ? 9.5 : 14))
                    .tracking(small ? 0.2 : 1)
                    .lineSpacing(small ? 1 : 2.5)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .foregroundStyle(Color(red: 0.93, green: 0.95, blue: 0.97))
                    .padding(.leading, leftInset + 3)
                    .padding(.trailing, inset + 3)
                    .padding(.top, h * 0.24)
                    .frame(width: w)
                if !small, let author, !author.isEmpty {
                    Text(author)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color(red: 0.93, green: 0.95, blue: 0.97).opacity(0.66))
                        .lineLimit(1)
                        .padding(.leading, leftInset)
                        .padding(.trailing, inset)
                        .frame(width: w, height: h - 12, alignment: .bottom)
                }
            }
            .frame(width: w, height: h)
        }
    }
}
