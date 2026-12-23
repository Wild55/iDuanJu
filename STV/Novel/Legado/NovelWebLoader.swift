import Foundation
import Combine

/// Fetches 书源 chapters on demand (and the next ones ahead of the reader), caching them on disk.
@MainActor
final class NovelWebLoader: ObservableObject {
    static let shared = NovelWebLoader()
    struct RevisionEvent: Equatable {
        var seq = 0
        var bookID: String?
        var chapter: Int?
    }
    /// Bumped whenever a chapter arrives or fails, so open readers re-paginate.
    @Published private(set) var revision = 0
    @Published private(set) var lastEvent = RevisionEvent()
    @Published private(set) var failed: [String: String] = [:]
    private var failedAt: [String: Date] = [:]
    private var running: [String: Task<Void, Error>] = [:]
    private var prefetchDrivers: [String: Task<Void, Never>] = [:]
    private var speculative: [String: Set<String>] = [:]
    private var demand: [String: Set<UUID>] = [:]
    private var readerRequests: [String: [String: Task<Void, Never>]] = [:]
    private var prefetchFailures: [String: Int] = [:]
    private var activeReaderBook: String?
    private var downloads: [String: Task<Void, Never>] = [:]
    struct DownloadState {
        var completed = 0
        var total = 0
        var failures = 0
        var active = false
        var message = ""
    }
    @Published private(set) var downloadStates: [String: DownloadState] = [:]
    private let store = NovelStore.shared

    private func key(_ b: NovelBook, _ i: Int) -> String { NovelStore.chapterFile(b, i).path }

    private func bumpRevision(bookID: String? = nil, chapter: Int? = nil) {
        revision += 1
        lastEvent = RevisionEvent(seq: revision, bookID: bookID, chapter: chapter)
    }

    func error(_ b: NovelBook, _ i: Int) -> String? {
        let k = key(b, i)
        if let msg = failed[k], let ts = failedAt[k], Date().timeIntervalSince(ts) > 15,
           (msg.contains("频繁") || msg.contains("最多") || msg.contains("RATE_LIMIT") || msg.contains("超时")) {
            failed[k] = nil
            failedAt[k] = nil
            return nil
        }
        return failed[k]
    }
    func isLoading(_ b: NovelBook, _ i: Int) -> Bool { running[key(b, i)] != nil }

    func clearDownloadMessage(_ bookID: String) {
        if downloadStates[bookID]?.active != true {
            downloadStates[bookID] = nil
        } else {
            downloadStates[bookID]?.message = ""
            downloadStates[bookID]?.failures = 0
        }
    }

    func ensure(_ b: NovelBook, _ i: Int) {
        guard b.isWeb, b.chapters.indices.contains(i), !store.isCached(b, i) else { return }
        let k = key(b, i)
        if let ts = failedAt[k], Date().timeIntervalSince(ts) > 15 {
            failed[k] = nil
            failedAt[k] = nil
        }
        guard running[k] == nil, failed[k] == nil else { return }
        readerRequests[b.id, default: [:]][k] = Task {
            defer { readerRequests[b.id]?[k] = nil }
            try? await load(b, i)
        }
    }

    func load(_ b: NovelBook, _ i: Int, speculativeOnly: Bool = false) async throws {
        guard b.isWeb, b.chapters.indices.contains(i), !store.isCached(b, i) else { return }
        let k = key(b, i)
        try Task.checkCancellation()
        let owner = UUID()
        if !speculativeOnly { demand[k, default: []].insert(owner) }
        defer { demand[k]?.remove(owner); if demand[k]?.isEmpty == true { demand[k] = nil } }
        func wait(_ task: Task<Void, Error>) async throws {
            try await withTaskCancellationHandler {
                try await task.value
                try Task.checkCancellation()
            } onCancel: {
                guard !speculativeOnly else { return }
                Task { @MainActor in
                    self.demand[k]?.remove(owner)
                    if self.demand[k]?.isEmpty != false { task.cancel() }
                }
            }
        }
        if let task = running[k] { return try await wait(task) }
        if let pluginID = PluginNovelSource.pluginID(from: b.sourceURL) {
            return try await loadPluginChapter(b, i, pluginID: pluginID, key: k, wait)
        }
        guard let source = LegadoSourceStore.shared.source(b.sourceURL ?? ""), let urls = b.chapterURLs, urls.indices.contains(i) else {
            failed[k] = "书源已删除，无法加载"
            bumpRevision(bookID: b.id, chapter: i)
            throw LegadoError.empty("书源已删除，无法加载")
        }
        let chapter = LegadoChapter(title: b.chapters[i].title, url: urls[i],index:i)
        let next = urls.indices.contains(i + 1) ? urls[i + 1] : nil
        let bookInfo: [String: Any] = ["name": b.title, "author": b.author ?? "", "bookUrl": b.bookURL ?? "", "tocUrl": b.tocURL ?? ""]
        nonisolated(unsafe) let info = bookInfo
        let task = Task<Void, Error> {
            do {
                let text = try await LegadoClient.run { try LegadoClient.content(source, chapter: chapter, nextChapterURL: next, book: info) }
                // Chapter heading first, like imported books, so the reader styles it.
                let full = text.hasPrefix(chapter.title) ? text : chapter.title + "\n" + text
                try Task.checkCancellation()
                guard store.book(b.id) != nil else { throw CancellationError() }
                try store.cache(b, i, full)
                failed[k] = nil
                failedAt[k] = nil
            } catch {
                if error is CancellationError || Task.isCancelled { failed[k] = nil; failedAt[k] = nil }
                else {
                    failed[k] = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    failedAt[k] = Date()
                }
                throw error
            }
        }
        running[k] = task
        defer { running[k] = nil; bumpRevision(bookID: b.id, chapter: i) }
        try await wait(task)
    }

    func retry(_ b: NovelBook, _ i: Int) {
        failed[key(b, i)] = nil
        ensure(b, i)
        bumpRevision(bookID: b.id, chapter: i)
    }

    /// Same bounded neighbor-first policy as the Android implementation; no UI appearance changes.
    static func prefetchIndices(around i: Int, total: Int, count: Int) -> [Int] {
        guard (0..<total).contains(i), count > 0 else { return [] }
        let forward = min(20, count)
        var result = [i + 1, i - 1]
        if forward >= 2 { result += (2...forward).map { i + $0 } }
        if min(5, forward) >= 2 { result += (2...min(5, forward)).map { i - $0 } }
        var seen = Set<Int>()
        return result.filter { (0..<total).contains($0) && seen.insert($0).inserted }
    }

    func cancelPrefetch(_ book: NovelBook) { cancelReader(book.id, keeping: []) }

    private func cancelReader(_ id: String, keeping: Set<String>) {
        prefetchDrivers[id]?.cancel(); prefetchDrivers[id] = nil
        for k in speculative[id] ?? [] where !keeping.contains(k) && demand[k]?.isEmpty != false { running[k]?.cancel() }
        speculative[id] = speculative[id]?.intersection(keeping)
        for (k, task) in readerRequests[id] ?? [:] where !keeping.contains(k) { task.cancel() }
    }

    func prefetch(_ b: NovelBook, around i: Int) {
        guard !b.isMediaSource else { return }
        if let old = activeReaderBook, old != b.id { cancelReader(old, keeping: []) }
        activeReaderBook = b.id
        let count = min(20, max(0, UserDefaults.standard.object(forKey: "novel.prefetch") as? Int ?? 3))
        let indices = Self.prefetchIndices(around: i, total: b.chapters.count, count: count)
        let wanted = Set(([i] + indices).filter { b.chapters.indices.contains($0) }.map { key(b, $0) })
        cancelReader(b.id, keeping: wanted)
        ensure(b, i)
        guard !indices.isEmpty else { return }
        prefetchDrivers[b.id] = Task {
            for j in indices {
                guard !Task.isCancelled, store.book(b.id) != nil else { return }
                let k = key(b, j)
                guard prefetchFailures[k, default: 0] < 3 else { continue }
                speculative[b.id, default: []].insert(k)
                do { try await load(b, j, speculativeOnly: true); prefetchFailures[k] = nil }
                catch is CancellationError { return }
                catch { prefetchFailures[k, default: 0] += 1 }
                speculative[b.id]?.remove(k)
            }
        }
    }

    func download(_ book: NovelBook, from: Int, count: Int?) {
        guard downloads[book.id] == nil, !book.chapters.isEmpty else { return }
        let start = min(max(0, from), book.chapters.count)
        let end = count.map { min(book.chapters.count, start + max(0, $0)) } ?? book.chapters.count
        downloadStates[book.id] = DownloadState(total: end - start, active: true)
        downloads[book.id] = Task {
            defer { downloads[book.id] = nil; downloadStates[book.id]?.active = false }
            let source = LegadoSourceStore.shared.source(book.sourceURL ?? "")
            let batchSize = (source?.supportsContentBatch == true) ? max(2, source?.maxBatchSize ?? 0) : 0
            let urls = book.chapterURLs ?? []
            var i = start
            while i < end {
                if Task.isCancelled || store.book(book.id) == nil { downloadStates[book.id]?.message = "已暂停，可继续下载"; return }
                if batchSize > 1, let src = source {
                    var pending: [(Int, LegadoChapter)] = []
                    var j = i
                    while j < end && pending.count < batchSize {
                        if !store.isCached(book, j), urls.indices.contains(j) {
                            pending.append((j, LegadoChapter(title: book.chapters[j].title, url: urls[j], index: j)))
                        } else if store.isCached(book, j) {
                            downloadStates[book.id]?.completed += 1
                        }
                        j += 1
                    }
                    if pending.count > 1 {
                        let bookInfo: [String: Any] = ["name": book.title, "author": book.author ?? "", "bookUrl": book.bookURL ?? "", "tocUrl": book.tocURL ?? ""]
                        nonisolated(unsafe) let info = bookInfo
                        let chs = pending.map(\.1)
                        let batchMap = (try? await LegadoClient.run { try LegadoClient.contentBatch(src, chapters: chs, book: info) }) ?? [:]
                        var missed: [Int] = []
                        for (idx, ch) in pending {
                            if let text = batchMap[ch.url], !text.isEmpty {
                                let full = text.hasPrefix(ch.title) ? text : ch.title + "\n" + text
                                try? store.cache(book, idx, full)
                                downloadStates[book.id]?.completed += 1
                            } else {
                                missed.append(idx)
                            }
                        }
                        bumpRevision(bookID: book.id, chapter: nil)
                        for idx in missed {
                            if Task.isCancelled || store.book(book.id) == nil { downloadStates[book.id]?.message = "已暂停，可继续下载"; return }
                            do {
                                try await load(book, idx)
                                downloadStates[book.id]?.completed += 1
                            } catch {
                                downloadStates[book.id]?.failures += 1
                                downloadStates[book.id]?.message = error.localizedDescription
                                return
                            }
                        }
                        i = j
                        continue
                    }
                }
                do {
                    try await load(book, i)
                    downloadStates[book.id]?.completed += 1
                    downloadStates[book.id]?.message = ""
                } catch {
                    let desc = error.localizedDescription
                    if (desc.contains("频繁") || desc.contains("最多") || desc.contains("RATE_LIMIT")), !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        failed[key(book, i)] = nil
                        failedAt[key(book, i)] = nil
                        if let _ = try? await load(book, i) {
                            downloadStates[book.id]?.completed += 1
                            downloadStates[book.id]?.message = ""
                            i += 1
                            continue
                        }
                    }
                    downloadStates[book.id]?.failures += 1
                    downloadStates[book.id]?.message = desc
                    // A blocked/login-required source must not fan out across an entire book.
                    return
                }
                i += 1
            }
            if downloadStates[book.id]?.failures == 0 { downloadStates[book.id]?.message = "下载完成，已可离线阅读" }
        }
    }

    func stopDownload(_ book: NovelBook) { downloads[book.id]?.cancel() }

    /// One chapter of a `type: "novel"` plugin book (SPEC_ZH §6.6), cached exactly like 书源 chapters.
    private func loadPluginChapter(_ b: NovelBook, _ i: Int, pluginID: String, key k: String,
                                   _ wait: (Task<Void, Error>) async throws -> Void) async throws {
        guard let urls = b.chapterURLs, urls.indices.contains(i) else {
            failed[k] = "目录缺失，请刷新目录"
            bumpRevision(bookID: b.id, chapter: i)
            throw LegadoError.empty("目录缺失，请刷新目录")
        }
        let title = b.chapters[i].title
        let bookID = b.bookURL ?? ""
        let chapterID = urls[i]
        let task = Task<Void, Error> {
            do {
                let content = try await JSNovelProvider(pluginID: pluginID).content(bookID: bookID, chapterID: chapterID)
                let full = PluginNovelText.body(content, fallbackTitle: title)
                try Task.checkCancellation()
                guard store.book(b.id) != nil else { throw CancellationError() }
                try store.cache(b, i, full)
                failed[k] = nil
                failedAt[k] = nil
            } catch {
                if error is CancellationError || Task.isCancelled { failed[k] = nil; failedAt[k] = nil }
                else {
                    failed[k] = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    failedAt[k] = Date()
                }
                throw error
            }
        }
        running[k] = task
        defer { running[k] = nil; bumpRevision(bookID: b.id, chapter: i) }
        try await wait(task)
    }

    /// Re-reads the 目录 (new chapters of an ongoing book). Returns the new chapter count.
    func refreshToc(_ b: NovelBook) async throws -> Int {
        if let pluginID = PluginNovelSource.pluginID(from: b.sourceURL) {
            let list = try await JSNovelProvider(pluginID: pluginID).allChapters(bookID: b.bookURL ?? "")
            if list.count >= b.chapters.count && !list.isEmpty { store.updatePluginToc(b, list) }
            return list.count
        }
        guard let source = LegadoSourceStore.shared.source(b.sourceURL ?? ""), let toc = b.tocURL else { return b.chapters.count }
        let book = ["name": b.title, "author": b.author ?? "", "bookUrl": b.bookURL ?? "", "tocUrl": toc]
        let list = try await LegadoClient.run { try LegadoClient.toc(source, tocURL: toc, book: book) }
        if list.count >= b.chapters.count { store.updateToc(b, list) }
        return list.count
    }
}
