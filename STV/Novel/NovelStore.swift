import Foundation
import Combine
import CryptoKit

/// A book on the shelf. Imported files are converted once to `book.txt` (UTF-8) + chapter ranges, so
/// TXT and EPUB read the same way. Stored under Documents/Novels/<id>/.
struct NovelBook: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var author: String?
    var format: String
    var chapters: [NovelChapter]
    var hasCover: Bool
    var addedAt: Date
    // 书源 books: chapters are fetched on demand and cached under <dir>/ch/<index>.txt.
    var sourceURL: String?
    var bookURL: String?
    var tocURL: String?
    var coverURL: String?
    var chapterURLs: [String]?
    /// Legado `bookSourceType`（0 文本 / 1 音频 / 2 漫画 / 3 文件 / 4 视频）；旧版缓存与插件书源为 nil。
    var bookSourceType: Int? = nil
    /// 插件书架元数据（云端 `accountBookshelf` 的 pinned/sortOrder/groupName）；本地 TXT/EPUB 为 nil。
    var pluginGroup: String?
    var pluginPinned: Bool?
    var pluginSortOrder: Int?

    var isWeb: Bool { sourceURL != nil }
}

struct NovelProgress: Codable, Hashable {
    var chapter: Int
    /// UTF-16 offset inside the chapter where the current page starts.
    var offset: Int
    var updatedAt: Date
    /// Optional audio playback position in seconds for audiobook / 听书 resume.
    var audioPositionSec: Double? = nil
}

/// LWW deletion tombstones for novel shelf books so removals propagate across devices.
struct NovelShelfMeta: Codable, Equatable {
    /// Canonical book key (`web|<sourceURL>|<bookURL>` or `local|<title>|<author>`) -> deletion epoch ms.
    var deletedBooks: [String: Int64] = [:]
}

@MainActor
final class NovelStore: ObservableObject {
    static let shared = NovelStore()
    @Published private(set) var books: [NovelBook] = []
    @Published private(set) var progress: [String: NovelProgress] = [:]
    /// Cloud shelf rows (`accountBookshelf`) for books this device has not opened yet, keyed by plugin id.
    @Published private(set) var cloudShelf: [String: [PluginNovelShelfItem]] = [:]
    private(set) var shelfMeta: NovelShelfMeta = NovelShelfMeta()
    private var textCache: [String: String] = [:]
    private var migratedBooks: Set<String> = []
    private let d = UserDefaults.standard

    private init() {
        if let w = Self.warm {
            (books, progress) = (w.books, w.progress)
            Self.warm = nil
        } else {
            books = Self.decode("stv.novel.books") ?? []
            progress = Self.decode("stv.novel.progress") ?? [:]
        }
        shelfMeta = Self.decode("stv.novel.meta") ?? NovelShelfMeta()
        Self.prewarmed = true
    }

    nonisolated static func canonicalKey(for b: NovelBook) -> String {
        if let src = b.sourceURL, !src.isEmpty, let url = b.bookURL, !url.isEmpty {
            return "web|\(src)|\(url)"
        }
        return "local|\(b.title)|\(b.author ?? "")"
    }

    private static var warm: (books: [NovelBook], progress: [String: NovelProgress])?
    private static var prewarmed = false
    /// Books carry their chapter lists (thousands of entries). Decoded in the background shortly after launch, so the first
    /// frame of the 小说 page does not wait for it.
    static func prewarm() async {
        guard !prewarmed else { return }
        prewarmed = true
        let w = await Task.detached(priority: .utility) { (books: Self.decode("stv.novel.books") ?? [NovelBook](), progress: Self.decode("stv.novel.progress") ?? [String: NovelProgress]()) }.value
        warm = w
        _ = shared
        warm = nil
    }

    nonisolated static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Novels", isDirectory: true)
    }
    nonisolated static func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    nonisolated static func coverURL(_ id: String) -> URL { dir(id).appendingPathComponent("cover") }

    /// Shelf order: 云端置顶 → `sortOrder` → 最近阅读/导入。`pluginPinned`/`pluginSortOrder` 来自插件书架。
    var shelf: [NovelBook] {
        books.sorted { a, b in
            let ap = a.pluginPinned == true, bp = b.pluginPinned == true
            if ap != bp { return ap }
            switch (a.pluginSortOrder, b.pluginSortOrder) {
            case let (x?, y?) where x != y: return x < y
            case (.some, .none): return true
            case (.none, .some): return false
            default: break
            }
            return (progress[a.id]?.updatedAt ?? a.addedAt) > (progress[b.id]?.updatedAt ?? b.addedAt)
        }
    }

    /// 书架分组（插件 `groupName`；本地/书源书归到「书架」），组内顺序同 [shelf]。
    var shelfGroups: [(name: String, books: [NovelBook])] {
        var order: [String] = []
        var map: [String: [NovelBook]] = [:]
        for b in shelf {
            let g = (b.pluginGroup?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "书架"
            if map[g] == nil { order.append(g); map[g] = [] }
            map[g]?.append(b)
        }
        // 「书架」永远是第一组，其余按云端顺序出现。
        if let i = order.firstIndex(of: "书架"), i != 0 {
            order.remove(at: i); order.insert("书架", at: 0)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    /// Imports files picked in the document picker (copied temp URLs or security-scoped URLs). Returns per-file errors.
    func importFiles(_ urls: [URL], removeTemp: Bool = false) async -> [String] {
        var errors: [String] = []
        for url in urls {
            let fallbackName = url.lastPathComponent
            do {
                let (parsed, ext) = try await Task.detached(priority: .userInitiated) { () throws -> (NovelParsed, String) in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                        if removeTemp { try? FileManager.default.removeItem(at: url) }
                    }
                    let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                    let name = url.lastPathComponent
                    let ext = url.pathExtension.lowercased()
                    return (try NovelImport.parse(data, fileName: name), ext)
                }.value
                try add(parsed, format: ext)
            } catch {
                errors.append("\(fallbackName)：\(error.localizedDescription)")
            }
        }
        return errors
    }

    @discardableResult
    func add(_ p: NovelParsed, format: String) throws -> NovelBook {
        let id = UUID().uuidString
        let dir = Self.dir(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(p.text.utf8).write(to: dir.appendingPathComponent("book.txt"))
        if let c = p.cover { try? c.write(to: Self.coverURL(id)) }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        var book = NovelBook(id: id, title: p.title, author: p.author, format: format.isEmpty ? "txt" : format,
            chapters: p.chapters, hasCover: p.cover != nil, addedAt: Date())
        let cKey = Self.canonicalKey(for: book)
        if let prevDel = shelfMeta.deletedBooks.removeValue(forKey: cKey) {
            book.addedAt = Date(timeIntervalSince1970: Double(max(nowMs, prevDel + 1)) / 1000.0)
            save(shelfMeta, "stv.novel.meta")
        }
        books.insert(book, at: 0)
        save(books, "stv.novel.books")
        return book
    }

    func remove(_ b: NovelBook) {
        let cKey = Self.canonicalKey(for: b)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let addedMs = Int64((b.addedAt.timeIntervalSince1970 * 1000.0).rounded())
        let progMs = progress[b.id].map { Int64(($0.updatedAt.timeIntervalSince1970 * 1000.0).rounded()) } ?? 0
        shelfMeta.deletedBooks[cKey] = max(nowMs, addedMs + 1, progMs + 1, (shelfMeta.deletedBooks[cKey] ?? 0) + 1)
        if shelfMeta.deletedBooks.count > 400 {
            let keep = shelfMeta.deletedBooks.sorted { $0.value > $1.value }.prefix(400)
            shelfMeta.deletedBooks = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        books.removeAll { $0.id == b.id }
        progress[b.id] = nil
        readTime[b.id] = nil
        textCache[b.id] = nil
        migratedBooks.remove(b.id)
        try? FileManager.default.removeItem(at: Self.dir(b.id))
        save(books, "stv.novel.books")
        save(progress, "stv.novel.progress")
        save(shelfMeta, "stv.novel.meta")
        d.set(readTime, forKey: "stv.novel.readTime")
        if let pluginID = PluginNovelSource.pluginID(from: b.sourceURL), let bookID = b.bookURL, !bookID.isEmpty {
            PluginAccountManager.shared.syncNovelShelfItemAsync(pluginID: pluginID, bookID: bookID, inShelf: false)
        }
    }

    nonisolated static func chapterFile(_ b: NovelBook, _ i: Int) -> URL {
        if let urls = b.chapterURLs, urls.indices.contains(i) {
            let identity = (b.sourceURL ?? "") + "\n" + (b.bookURL ?? "") + "\n" + urls[i]
            let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
            return dir(b.id).appendingPathComponent("chapters/" + digest + ".txt")
        }
        return dir(b.id).appendingPathComponent("ch/\(i).txt")
    }

    func isCached(_ b: NovelBook, _ i: Int) -> Bool {
        guard b.chapters.indices.contains(i) else { return false }
        if !b.isWeb { return true }
        migrateLegacyCache(b)
        return ((try? FileManager.default.attributesOfItem(atPath: Self.chapterFile(b, i).path)[.size] as? NSNumber)?.intValue ?? 0) > 0
    }

    func cache(_ b: NovelBook, _ i: Int, _ text: String) throws {
        guard books.contains(where: { $0.id == b.id }), b.chapters.indices.contains(i), !text.isEmpty else { throw LegadoError.empty("书籍已删除或章节为空") }
        let f = Self.chapterFile(b, i)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: f, options: .atomic)
    }

    func cachedCount(_ book: NovelBook) -> Int {
        if !book.isWeb { return book.chapters.count }
        migrateLegacyCache(book)
        return Self.fastCachedCount(book)
    }

    /// Counts non-empty cached chapter files with a single directory scan instead of per-chapter SHA256 + stat().
    nonisolated static func fastCachedCount(_ book: NovelBook) -> Int {
        if !book.isWeb { return book.chapters.count }
        let subdir = book.chapterURLs != nil ? "chapters" : "ch"
        let folder = dir(book.id).appendingPathComponent(subdir)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var count = 0
        for file in files where file.pathExtension == "txt" {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > 0 { count += 1 }
        }
        return min(count, book.chapters.count)
    }

    func transferProgress(from old: NovelBook, to new: NovelBook) {
        guard !new.chapters.isEmpty, let progress = progress[old.id] else { return }
        func normal(_ s: String) -> String { s.components(separatedBy: .whitespacesAndNewlines).joined() }
        let title = old.chapters.indices.contains(progress.chapter) ? normal(old.chapters[progress.chapter].title) : ""
        let index = new.chapters.firstIndex { !title.isEmpty && normal($0.title) == title } ?? min(progress.chapter, new.chapters.count - 1)
        // Chapter bodies differ between sources: preserve the chapter, start at its beginning.
        record(new, chapter: index, offset: 0)
    }

    /// Adds a book found through a 书源 (or returns the one already on the shelf).
    @discardableResult
    func addWeb(_ item: LegadoSearchItem, info: LegadoBookInfo?, toc: [LegadoChapter]) -> NovelBook {
        let resolvedSourceType = LegadoSourceStore.shared.source(item.sourceURL)?.bookSourceType
        if let b = webBook(source: item.sourceURL, url: item.bookURL) {
            if b.bookSourceType == nil, let resolvedSourceType,
               let idx = books.firstIndex(where: { $0.id == b.id }) {
                books[idx].bookSourceType = resolvedSourceType
                save(books, "stv.novel.books")
                return books[idx]
            }
            return b
        }
        // Synthetic 1000-character slots keep the shared position maths (fraction, slider) chapter-based.
        let chapters = toc.enumerated().map { NovelChapter(title: $1.title, start: $0 * 1000, end: ($0 + 1) * 1000) }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        var b = NovelBook(id: UUID().uuidString, title: info?.name.isEmpty == false ? info!.name : item.name,
            author: (info?.author).flatMap { $0.isEmpty ? nil : $0 } ?? (item.author.isEmpty ? nil : item.author),
            format: "web", chapters: chapters, hasCover: false, addedAt: Date())
        b.sourceURL = item.sourceURL
        b.bookURL = item.bookURL
        b.tocURL = info?.tocURL ?? item.bookURL
        b.coverURL = (info?.cover).flatMap { $0.isEmpty ? nil : $0 } ?? (item.cover.isEmpty ? nil : item.cover)
        b.chapterURLs = toc.map(\.url)
        b.bookSourceType = resolvedSourceType
        let cKey = Self.canonicalKey(for: b)
        if let prevDel = shelfMeta.deletedBooks.removeValue(forKey: cKey) {
            b.addedAt = Date(timeIntervalSince1970: Double(max(nowMs, prevDel + 1)) / 1000.0)
            save(shelfMeta, "stv.novel.meta")
        }
        let bookDir = Self.dir(b.id)
        try? FileManager.default.createDirectory(at: bookDir, withIntermediateDirectories: true)
        books.insert(b, at: 0)
        save(books, "stv.novel.books")
        return b
    }

    func webBook(source: String, url: String) -> NovelBook? { books.first { $0.sourceURL == source && $0.bookURL == url } }

    // MARK: - idj1 novel plugins (`type: "novel"`, source `plugin:<pluginId>`)

    /// Adds (or refreshes) a book served by a novel plugin. Chapter cache identity follows chapter ids, exactly
    /// like 书源 books, so a re-ordered TOC never mixes chapter bodies.
    @discardableResult
    func addPluginBook(pluginID: String, item: PluginNovelItem, chapters: [PluginNovelChapter],
                       group: String? = nil, pinned: Bool? = nil, sortOrder: Int? = nil) -> NovelBook {
        let source = PluginNovelSource.key(pluginID)
        if var existing = webBook(source: source, url: item.id) {
            if let i = books.firstIndex(where: { $0.id == existing.id }) {
                if !item.author.isEmpty { books[i].author = item.author }
                if !item.cover.isEmpty { books[i].coverURL = item.cover }
                if !item.title.isEmpty { books[i].title = item.title }
                if let group { books[i].pluginGroup = group }
                if let pinned { books[i].pluginPinned = pinned }
                if let sortOrder { books[i].pluginSortOrder = sortOrder }
                existing = books[i]
                save(books, "stv.novel.books")
            }
            if !chapters.isEmpty { updatePluginToc(existing, chapters) }
            return book(existing.id) ?? existing
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        var book = NovelBook(
            id: UUID().uuidString,
            title: item.title,
            author: item.author.isEmpty ? nil : item.author,
            format: "web",
            chapters: chapters.enumerated().map { NovelChapter(title: $1.title, start: $0 * 1000, end: ($0 + 1) * 1000) },
            hasCover: false,
            addedAt: Date()
        )
        book.sourceURL = source
        book.bookURL = item.id
        book.tocURL = item.id
        book.coverURL = item.cover.isEmpty ? nil : item.cover
        book.chapterURLs = chapters.map(\.id)
        book.pluginGroup = group
        book.pluginPinned = pinned
        book.pluginSortOrder = sortOrder
        let cKey = Self.canonicalKey(for: book)
        if let prevDel = shelfMeta.deletedBooks.removeValue(forKey: cKey) {
            book.addedAt = Date(timeIntervalSince1970: Double(max(nowMs, prevDel + 1)) / 1000.0)
            save(shelfMeta, "stv.novel.meta")
        }
        try? FileManager.default.createDirectory(at: Self.dir(book.id), withIntermediateDirectories: true)
        books.insert(book, at: 0)
        cloudShelf[pluginID]?.removeAll { $0.id == item.id }
        save(books, "stv.novel.books")
        return book
    }

    /// A plugin book's TOC replaced in place (cache files follow chapter ids, not row positions).
    func updatePluginToc(_ b: NovelBook, _ chapters: [PluginNovelChapter]) {
        guard let i = books.firstIndex(where: { $0.id == b.id }), !chapters.isEmpty else { return }
        books[i].chapters = chapters.enumerated().map { NovelChapter(title: $1.title, start: $0 * 1000, end: ($0 + 1) * 1000) }
        books[i].chapterURLs = chapters.map(\.id)
        save(books, "stv.novel.books")
    }

    /// Merges `accountBookshelf` rows: books already on the shelf get the newer read position (LWW), the rest are
    /// kept as cloud-only rows so the shelf UI can offer "从云端加入". Returns how many local books were updated.
    @discardableResult
    func mergeCloudShelf(pluginID: String, items: [PluginNovelShelfItem]) -> Int {
        let source = PluginNovelSource.key(pluginID)
        var applied = 0
        var booksDirty = false
        var cloudOnly: [PluginNovelShelfItem] = []
        for row in items {
            let cKey = "web|\(source)|\(row.id)"
            let deletedAt = shelfMeta.deletedBooks[cKey] ?? 0
            let rowMs = max(row.readAtMs, row.updatedAtMs, row.addedAtMs)
            if deletedAt > 0 && rowMs <= deletedAt { continue }   // 本地删除墓碑优先
            guard let bookIdx = books.firstIndex(where: { $0.sourceURL == source && $0.bookURL == row.id }) else {
                cloudOnly.append(row)
                continue
            }
            if let g = row.groupName, books[bookIdx].pluginGroup != g {
                books[bookIdx].pluginGroup = g; booksDirty = true
            }
            if books[bookIdx].pluginPinned != row.pinned {
                books[bookIdx].pluginPinned = row.pinned; booksDirty = true
            }
            if let s = row.sortOrder, books[bookIdx].pluginSortOrder != s {
                books[bookIdx].pluginSortOrder = s; booksDirty = true
            }
            if !row.cover.isEmpty && (books[bookIdx].coverURL ?? "").isEmpty {
                books[bookIdx].coverURL = row.cover; booksDirty = true
            }
            let book = books[bookIdx]
            let cloudMs = row.readAtMs > 0 ? row.readAtMs : row.updatedAtMs
            let localMs = progress[book.id].map { Int64(($0.updatedAt.timeIntervalSince1970 * 1000.0).rounded()) } ?? 0
            let resolvedIndex: Int? = {
                if let idx = row.chapterIndex, idx >= 0 { return idx }
                if let cid = row.chapterID, let urls = book.chapterURLs { return urls.firstIndex(of: cid) }
                return nil
            }()
            if cloudMs > localMs, let index = resolvedIndex, !book.chapters.isEmpty {
                progress[book.id] = NovelProgress(chapter: min(index, max(0, book.chapters.count - 1)), offset: 0,
                                                  updatedAt: Date(timeIntervalSince1970: Double(cloudMs) / 1000.0))
                applied += 1
                if shelfMeta.deletedBooks.removeValue(forKey: cKey) != nil { save(shelfMeta, "stv.novel.meta") }
            }
        }
        if booksDirty { save(books, "stv.novel.books") }
        if !cloudOnly.isEmpty || cloudShelf[pluginID] != nil { cloudShelf[pluginID] = cloudOnly }
        if applied > 0 { save(progress, "stv.novel.progress") }
        return applied
    }

    /// Cloud-only rows the user has not adopted on this device.
    func cloudShelfRows(pluginID: String) -> [PluginNovelShelfItem] { cloudShelf[pluginID] ?? [] }

    /// Legacy indexed files must be migrated once, before any TOC changes.
    private func migrateLegacyCache(_ b: NovelBook) {
        guard b.isWeb, !migratedBooks.contains(b.id) else { return }
        let bookDir = Self.dir(b.id)
        let marker = bookDir.appendingPathComponent("cache-v2.migrated")
        let fm = FileManager.default
        if fm.fileExists(atPath: marker.path) {
            migratedBooks.insert(b.id)
            return
        }
        let legacyDir = bookDir.appendingPathComponent("ch")
        do {
            if !fm.fileExists(atPath: bookDir.path) {
                try fm.createDirectory(at: bookDir, withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: legacyDir.path) {
                for j in b.chapters.indices {
                    let old = legacyDir.appendingPathComponent("\(j).txt")
                    let target = Self.chapterFile(b, j)
                    if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: target.path) {
                        let text = try String(contentsOf: old, encoding: .utf8)
                        if !text.isEmpty { try cache(b, j, text) }
                    }
                }
            }
            try Data().write(to: marker, options: .atomic)
            migratedBooks.insert(b.id)
        } catch { /* Leave the marker absent so a failed write can be retried. */ }
    }

    /// New chapters from a refreshed TOC; cache identity follows URLs, not row positions.
    func updateToc(_ b: NovelBook, _ toc: [LegadoChapter]) {
        guard let i = books.firstIndex(where: { $0.id == b.id }), !toc.isEmpty else { return }
        migrateLegacyCache(books[i])
        books[i].chapters = toc.enumerated().map { NovelChapter(title: $1.title, start: $0 * 1000, end: ($0 + 1) * 1000) }
        books[i].chapterURLs = toc.map(\.url)
        save(books, "stv.novel.books")
    }

    func book(_ id: String) -> NovelBook? { books.first { $0.id == id } }

    func text(_ b: NovelBook) -> String {
        if let t = textCache[b.id] { return t }
        let t = (try? String(contentsOf: Self.dir(b.id).appendingPathComponent("book.txt"), encoding: .utf8)) ?? ""
        textCache = [b.id: t]   // one book at a time; texts can be tens of MB
        return t
    }

    func chapterText(_ b: NovelBook, _ i: Int) -> String {
        guard b.chapters.indices.contains(i) else { return "" }
        if b.isWeb { migrateLegacyCache(b); return (try? String(contentsOf: Self.chapterFile(b, i), encoding: .utf8)) ?? "" }
        let c = b.chapters[i]
        let ns = text(b) as NSString
        guard c.start >= 0, c.end >= c.start, c.end <= ns.length else { return "" }
        return ns.substring(with: NSRange(location: c.start, length: c.length))
    }

    /// Seconds spent in the reader per book (进度 panel: 阅读时长 / 约 N 小时后读完).
    @Published private(set) var readTime: [String: Double] = (UserDefaults.standard.dictionary(forKey: "stv.novel.readTime") as? [String: Double]) ?? [:]
    func addReadTime(_ b: NovelBook, _ seconds: Double) {
        guard seconds > 1 else { return }
        readTime[b.id, default: 0] += min(seconds, 3600)
        d.set(readTime, forKey: "stv.novel.readTime")
    }

    func record(_ b: NovelBook, chapter: Int, offset: Int, audioPositionSec: Double? = nil, forceSync: Bool = false) {
        let cKey = Self.canonicalKey(for: b)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let prevDel = shelfMeta.deletedBooks[cKey] ?? 0
        let stampMs = max(nowMs, prevDel + 1)
        if shelfMeta.deletedBooks.removeValue(forKey: cKey) != nil {
            save(shelfMeta, "stv.novel.meta")
        }
        let cleanPos: Double? = audioPositionSec.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        progress[b.id] = NovelProgress(
            chapter: chapter,
            offset: offset,
            updatedAt: Date(timeIntervalSince1970: Double(stampMs) / 1000.0),
            audioPositionSec: cleanPos
        )
        save(progress, "stv.novel.progress")
        reportPluginProgress(b, chapter: chapter, offset: offset, atMs: stampMs, force: forceSync)
    }

    /// Plugin-book shelves also push the read position to the site's official cloud bookshelf (throttled inside
    /// PluginAccountManager; failures surface as a sync note, never as a silent success).
    private func reportPluginProgress(_ b: NovelBook, chapter: Int, offset: Int, atMs: Int64, force: Bool = false) {
        guard let pluginID = PluginNovelSource.pluginID(from: b.sourceURL),
              let urls = b.chapterURLs, urls.indices.contains(chapter), b.chapters.indices.contains(chapter) else { return }
        let total = max(1, b.chapters.count)
        let ratio = min(1, max(0, (Double(chapter) + min(0.99, Double(offset) / 2000.0)) / Double(total)))
        let bookID = b.bookURL ?? ""
        let chapterID = urls[chapter]
        let index = chapter
        Task { @MainActor in
            PluginAccountManager.shared.reportNovelProgressAsync(
                pluginID: pluginID, bookID: bookID, chapterID: chapterID, chapterIndex: index,
                ratio: ratio, readAtMs: atMs, force: force
            )
        }
    }

    /// 0…1 through the whole book (by characters).
    func fraction(_ b: NovelBook) -> Double? {
        guard let p = progress[b.id], let last = b.chapters.last, last.end > 0, b.chapters.indices.contains(p.chapter) else { return nil }
        if b.isWeb { return Double(p.chapter + 1) / Double(b.chapters.count) }
        return min(1, Double(b.chapters[p.chapter].start + p.offset) / Double(last.end))
    }

    private nonisolated static func decode<T: Decodable>(_ key: String) -> T? { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
    private func save<T: Encodable>(_ v: T, _ key: String) { d.set(try? JSONEncoder().encode(v), forKey: key) }

    func reloadFromDefaults() {
        textCache.removeAll()
        migratedBooks.removeAll()
        books = Self.decode("stv.novel.books") ?? []
        progress = Self.decode("stv.novel.progress") ?? [:]
        shelfMeta = Self.decode("stv.novel.meta") ?? NovelShelfMeta()
        readTime = (d.dictionary(forKey: "stv.novel.readTime") as? [String: Double]) ?? [:]
    }

    /// Merges two novel shelves + progress + readTime using canonical keys (`web|sourceURL|bookURL`) and LWW deletion tombstones.
    nonisolated static func mergeState(
        localBooks: [NovelBook],
        localProgress: [String: NovelProgress],
        localReadTime: [String: Double],
        localMeta: NovelShelfMeta,
        incomingBooks: [NovelBook],
        incomingProgress: [String: NovelProgress],
        incomingReadTime: [String: Double],
        incomingMeta: NovelShelfMeta
    ) -> (books: [NovelBook], progress: [String: NovelProgress], readTime: [String: Double], meta: NovelShelfMeta) {
        var deleted = localMeta.deletedBooks
        for (k, v) in incomingMeta.deletedBooks where v > (deleted[k] ?? 0) {
            deleted[k] = v
        }

        // Index local books first so existing local UUIDs (and their disk directories) are preserved.
        var byKey: [String: NovelBook] = [:]
        var idToKey: [String: String] = [:]
        var keyToId: [String: String] = [:]

        for b in localBooks {
            let ck = canonicalKey(for: b)
            idToKey[b.id] = ck
            if byKey[ck] == nil {
                byKey[ck] = b
                keyToId[ck] = b.id
            }
        }
        for b in incomingBooks {
            let ck = canonicalKey(for: b)
            idToKey[b.id] = ck
            if var cur = byKey[ck] {
                // Keep local id/files, but enrich TOC & metadata if incoming is richer.
                if b.chapters.count > cur.chapters.count {
                    cur.chapters = b.chapters
                    cur.chapterURLs = b.chapterURLs
                }
                if (cur.coverURL ?? "").isEmpty, let c = b.coverURL, !c.isEmpty { cur.coverURL = c }
                if (cur.author ?? "").isEmpty, let a = b.author, !a.isEmpty { cur.author = a }
                if cur.bookSourceType == nil, let st = b.bookSourceType { cur.bookSourceType = st }
                if b.addedAt > cur.addedAt { cur.addedAt = b.addedAt }
                byKey[ck] = cur
            } else {
                byKey[ck] = b
                keyToId[ck] = b.id
            }
        }

        // Remap progress & readTime onto each canonical book's winning local ID.
        var mergedProg: [String: NovelProgress] = [:]
        func absorbProgress(_ map: [String: NovelProgress]) {
            for (rawId, p) in map {
                let targetId = idToKey[rawId].flatMap { keyToId[$0] } ?? rawId
                if let cur = mergedProg[targetId] {
                    if p.updatedAt >= cur.updatedAt { mergedProg[targetId] = p }
                } else {
                    mergedProg[targetId] = p
                }
            }
        }
        absorbProgress(localProgress)
        absorbProgress(incomingProgress)

        var mergedTime: [String: Double] = [:]
        func absorbTime(_ map: [String: Double]) {
            for (rawId, sec) in map {
                let targetId = idToKey[rawId].flatMap { keyToId[$0] } ?? rawId
                mergedTime[targetId] = max(mergedTime[targetId] ?? 0, sec)
            }
        }
        absorbTime(localReadTime)
        absorbTime(incomingReadTime)

        // Apply LWW deletion tombstones: delete if both addedAt and latest progress are <= deletedTs.
        var aliveBooks: [NovelBook] = []
        var aliveIDs = Set<String>()
        for (ck, book) in byKey {
            let delTs = deleted[ck] ?? 0
            let addedMs = Int64((book.addedAt.timeIntervalSince1970 * 1000.0).rounded())
            let progMs = mergedProg[book.id].map { Int64(($0.updatedAt.timeIntervalSince1970 * 1000.0).rounded()) } ?? 0
            let latestMs = max(addedMs, progMs)
            if delTs > 0 && latestMs <= delTs {
                mergedProg.removeValue(forKey: book.id)
                mergedTime.removeValue(forKey: book.id)
                continue
            }
            if delTs > 0 && latestMs > delTs {
                deleted.removeValue(forKey: ck)
            }
            aliveBooks.append(book)
            aliveIDs.insert(book.id)
        }
        aliveBooks.sort {
            (mergedProg[$0.id]?.updatedAt ?? $0.addedAt) > (mergedProg[$1.id]?.updatedAt ?? $1.addedAt)
        }
        let trimmedDeleted: [String: Int64] = deleted.count > 400
            ? Dictionary(uniqueKeysWithValues: deleted.sorted { $0.value > $1.value }.prefix(400).map { ($0.key, $0.value) })
            : deleted
        return (aliveBooks, mergedProg.filter { aliveIDs.contains($0.key) }, mergedTime.filter { aliveIDs.contains($0.key) }, NovelShelfMeta(deletedBooks: trimmedDeleted))
    }
}

/// Reader appearance, after WeRead: size, margins, line spacing, paper colour, typeface, indent, page turning.
@MainActor
final class NovelPrefs: ObservableObject {
    static let shared = NovelPrefs()
    enum Theme: Int, CaseIterable { case white, cream, green, night }

    @Published var fontSize: Double { didSet { d.set(fontSize, forKey: "stv.novel.font") } }
    /// 0 = 紧 … 1 = 松
    @Published var lineSpacing: Double { didSet { d.set(lineSpacing, forKey: "stv.novel.lineSpacing") } }
    /// 0 = 小 … 1 = 大
    @Published var margin: Double { didSet { d.set(margin, forKey: "stv.novel.margin") } }
    @Published var theme: Theme { didSet { d.set(theme.rawValue, forKey: "stv.novel.theme") } }
    @Published var turn: NovelTurnStyle { didSet { d.set(turn.rawValue, forKey: "stv.novel.turnStyle") } }
    /// `NovelFonts.all` id.
    @Published var fontID: String { didSet { d.set(fontID, forKey: "stv.novel.fontID") } }
    @Published var indent: Bool { didSet { d.set(indent, forKey: "stv.novel.indent") } }
    /// Single-tapping either left or right third advances to the next page (swipe right still goes back).
    @Published var tapBothNext: Bool { didSet { d.set(tapBothNext, forKey: "stv.novel.tapBothNext") } }
    private let d = UserDefaults.standard

    private init() {
        fontSize = d.object(forKey: "stv.novel.font") as? Double ?? 18
        lineSpacing = d.object(forKey: "stv.novel.lineSpacing") as? Double ?? 0.5
        margin = d.object(forKey: "stv.novel.margin") as? Double ?? 0.3
        theme = Theme(rawValue: d.integer(forKey: "stv.novel.theme")) ?? .white
        turn = (d.object(forKey: "stv.novel.turnStyle") as? Int).flatMap(NovelTurnStyle.init(rawValue:)) ?? .slide
        fontID = d.string(forKey: "stv.novel.fontID") ?? "system"
        indent = d.object(forKey: "stv.novel.indent") as? Bool ?? true
        tapBothNext = d.object(forKey: "stv.novel.tapBothNext") as? Bool ?? false
    }

    func reloadFromDefaults() {
        fontSize = d.object(forKey: "stv.novel.font") as? Double ?? 18
        lineSpacing = d.object(forKey: "stv.novel.lineSpacing") as? Double ?? 0.5
        margin = d.object(forKey: "stv.novel.margin") as? Double ?? 0.3
        theme = Theme(rawValue: d.integer(forKey: "stv.novel.theme")) ?? .white
        turn = (d.object(forKey: "stv.novel.turnStyle") as? Int).flatMap(NovelTurnStyle.init(rawValue:)) ?? .slide
        fontID = d.string(forKey: "stv.novel.fontID") ?? "system"
        indent = d.object(forKey: "stv.novel.indent") as? Bool ?? true
        tapBothNext = d.object(forKey: "stv.novel.tapBothNext") as? Bool ?? false
    }
}

enum NovelContinueTarget: Equatable {
    case reader
    case media(LegadoSource)
    case detail
}

extension NovelBook {
    /// Live Legado source if still installed in `LegadoSourceStore`.
    @MainActor
    var legadoSource: LegadoSource? {
        guard let sourceURL, PluginNovelSource.pluginID(from: sourceURL) == nil else { return nil }
        return LegadoSourceStore.shared.source(sourceURL)
    }

    /// Resolved Legado `bookSourceType` (prefers live source metadata, falls back to persisted `bookSourceType`).
    @MainActor
    var resolvedBookSourceType: Int? {
        legadoSource?.bookSourceType ?? bookSourceType
    }

    /// True for Legado audio (`1`) and video (`4`) sources that must open native media playback instead of the text reader.
    @MainActor
    var isMediaSource: Bool {
        if let source = legadoSource { return source.isMedia }
        return [1, 4].contains(bookSourceType ?? 0)
    }

    /// Reconstructs `[LegadoChapter]` from cached shelf metadata for launching `NovelMediaPlayer`.
    var legadoChapters: [LegadoChapter] {
        let urls = chapterURLs ?? []
        return chapters.enumerated().map { idx, ch in
            LegadoChapter(title: ch.title, url: urls.indices.contains(idx) ? urls[idx] : "", index: idx)
        }
    }

    /// Determines where the shelf's primary continue action should route this book.
    @MainActor
    var continueTarget: NovelContinueTarget {
        guard isMediaSource else { return .reader }
        if let source = legadoSource, !chapters.isEmpty {
            return .media(source)
        }
        return .detail
    }
}
