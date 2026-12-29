import Foundation
import Combine
import UserNotifications

struct WatchProgress: Codable, Hashable, Identifiable {
    var series: HGSeries
    var episodeIndex: Int
    var episodeNumber: Int
    var seconds: Double
    var duration: Double
    var updatedAt: Date
    var id: String { series.id }
    var fraction: Double { duration > 0 ? min(1, seconds / duration) : 0 }
    /// "看到第3集" for dramas, "看到 41:12" for single long videos.
    var resumeLabel: String { series.source.isLongVideo ? "看到 " + Fmt.clock(Int(seconds)) : "看到第\(episodeNumber)集" }
}

/// LWW tombstone metadata so deleted or cleared search history never resurrects on WebDAV / backup sync.
struct SearchHistoryMeta: Codable, Equatable {
    var added: [String: Int64] = [:]
    var deleted: [String: Int64] = [:]
    var clearedAt: Int64 = 0
}

/// LWW tombstone metadata so deleted or cleared watch/playback history never resurrects across devices.
struct WatchHistoryMeta: Codable, Equatable {
    /// Canonical portable sid -> deletion timestamp (epoch ms).
    var deleted: [String: Int64] = [:]
    /// Global clear timestamp (epoch ms); items updated at or before this timestamp are suppressed.
    var clearedAt: Int64 = 0
}

/// LWW tombstone metadata so removed or cleared favorites never resurrect across devices.
struct FavoritesMeta: Codable, Equatable {
    /// Canonical portable sid -> latest favorite timestamp (epoch ms).
    var added: [String: Int64] = [:]
    /// Canonical portable sid -> latest unfavorite/delete timestamp (epoch ms).
    var deleted: [String: Int64] = [:]
    /// Global clear timestamp (epoch ms).
    var clearedAt: Int64 = 0
}

/// Local-only watch history + favorites, persisted as JSON in UserDefaults.
@MainActor
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    /// Watch records as of the last structural change (new title, other episode, player closed). Samples taken while
    /// something plays stay in `live`: publishing them every few seconds redrew every page that shows history or
    /// favorites, and re-encoded the whole history on the main thread.
    @Published private(set) var progress: [String: WatchProgress] = [:]
    private(set) var progressMeta: WatchHistoryMeta = WatchHistoryMeta()
    private var live: [String: WatchProgress] = [:]
    private var persistTask: Task<Void, Never>?
    /// Bumped by every direct write, so a background encode that started earlier never overwrites it.
    private var writes = 0
    /// Every favorite incl. hidden sources; UI reads `favorites`, which hides locked/disabled sites.
    @Published private(set) var allFavorites: [HGSeries] = []
    private(set) var favoritesMeta: FavoritesMeta = FavoritesMeta()
    var favorites: [HGSeries] { allFavorites.filter { SourceGate.shared.isVisible($0) } }
    @Published private(set) var searchHistory: [String] = []
    private(set) var searchHistoryMeta: SearchHistoryMeta = SearchHistoryMeta()

    private let d = UserDefaults.standard
    private init() {
        progress = load("stv.progress") ?? [:]
        progressMeta = load("stv.progressMeta") ?? WatchHistoryMeta()
        allFavorites = load("stv.favorites") ?? []
        favoritesMeta = load("stv.favoritesMeta") ?? FavoritesMeta()
        searchHistory = load("stv.searchHistory") ?? []
        searchHistoryMeta = load("stv.searchHistoryMeta") ?? SearchHistoryMeta()
    }

    var continueWatching: [WatchProgress] {
        progress.merging(live) { $1 }.values.filter { SourceGate.shared.isVisible($0.series) }.sorted { $0.updatedAt > $1.updatedAt }
    }

    struct MissingPluginRecords: Identifiable, Equatable {
        let id: String
        var favorites = Set<String>()
        var history = Set<String>()
    }

    /// Disabled or locked plugins are still installed. Never infer removal from UI visibility.
    func missingPluginRecords(installed: Set<String>, protected: Set<String>) -> [MissingPluginRecords] {
        var groups: [String: MissingPluginRecords] = [:]
        func missing(_ source: DramaSource) -> String? {
            guard let id = source.pluginID, !installed.contains(id), !protected.contains(id) else { return nil }
            return id
        }
        for item in allFavorites {
            if let id = missing(item.source) {
                groups[id, default: MissingPluginRecords(id: id)].favorites.insert(item.id)
            }
        }
        for item in progress.merging(live, uniquingKeysWith: { $1 }).values {
            if let id = missing(item.series.source) {
                groups[id, default: MissingPluginRecords(id: id)].history.insert(item.id)
            }
        }
        return groups.values.sorted { $0.id < $1.id }
    }

    var missingPluginRecords: [MissingPluginRecords] {
        let gate = SourceGate.shared
        let locked = gate.homeFolders.filter { !gate.isFolderUnlocked($0) }.flatMap(\.sourceKeys)
        let protected = Set(locked.compactMap { key -> String? in
            for prefix in ["site:p.", "site:plugin:"] where key.hasPrefix(prefix) {
                return String(key.dropFirst(prefix.count))
            }
            return nil
        })
        return missingPluginRecords(installed: Set(PluginStore.shared.plugins.map(\.id)), protected: protected)
    }

    /// Revalidate the preview on confirmation. Write per-title tombstones, never a global clear.
    func clearMissingPluginRecords(_ preview: MissingPluginRecords) -> Bool {
        guard missingPluginRecords.contains(preview) else { return false }
        flush()
        removeFavorites(preview.favorites)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for id in preview.history {
            guard let item = progress.removeValue(forKey: id) else { continue }
            let sid = Self.portableSid(for: item.series)
            let stamp = Int64((item.updatedAt.timeIntervalSince1970 * 1000).rounded())
            progressMeta.deleted[sid] = max(now, stamp, progressMeta.deleted[sid] ?? 0)
        }
        if !preview.history.isEmpty { saveProgress() }
        return true
    }

    func progress(for s: HGSeries) -> WatchProgress? { live[s.id] ?? progress[s.id] }

    func record(_ s: HGSeries, index: Int, ep: Int, seconds: Double, duration: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        let old = progress(for: s)
        let psid = Self.portableSid(for: s)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let delTs = progressMeta.deleted[psid] ?? 0
        let floorMs = max(delTs, progressMeta.clearedAt)
        let stampMs = max(nowMs, floorMs + 1)
        if progressMeta.deleted.removeValue(forKey: psid) != nil {
            save(progressMeta, "stv.progressMeta")
        }
        live[s.id] = WatchProgress(series: s, episodeIndex: index, episodeNumber: ep, seconds: seconds,
                                   duration: duration.isFinite ? duration : 0,
                                   updatedAt: Date(timeIntervalSince1970: Double(stampMs) / 1000.0))
        if old == nil || old?.episodeIndex != index { publish() }
        persistSoon()
    }

    /// The player closed or the app went to the background: make the latest samples visible and durable.
    func flush() {
        guard !live.isEmpty || persistTask != nil else { return }
        publish()
        saveProgress()
    }

    private func saveProgress() {
        writes += 1
        persistTask?.cancel(); persistTask = nil
        progressMeta.deleted = Self.retainedDeletions(progressMeta.deleted)
        save(progress, "stv.progress")
        save(progressMeta, "stv.progressMeta")
    }

    private func publish() {
        guard !live.isEmpty else { return }
        progress.merge(live) { $1 }
        live.removeAll()
    }

    private func persistSoon() {
        guard persistTask == nil else { return }
        persistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.persistTask = nil
            let snapshot = self.progress.merging(self.live) { $1 }
            let stamp = self.writes
            let data = await Task.detached(priority: .utility) { try? JSONEncoder().encode(snapshot) }.value
            if let data, stamp == self.writes { self.d.set(data, forKey: "stv.progress") }
        }
    }

    /// Records from another store (TVBox v1 history): never replaces what is already known.
    func merge(_ list: [WatchProgress]) {
        let new = list.filter { progress(for: $0.series) == nil }
        guard !new.isEmpty else { return }
        publish()
        for p in new { progress[p.id] = p }
        saveProgress()
    }

    func removeProgress(_ s: HGSeries) {
        let existing = live[s.id] ?? progress[s.id]
        let existingMs = existing.map { Int64(($0.updatedAt.timeIntervalSince1970 * 1000.0).rounded()) } ?? 0
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let psid = Self.portableSid(for: s)
        progressMeta.deleted[psid] = max(nowMs, existingMs + 1, (progressMeta.deleted[psid] ?? 0) + 1)
        live[s.id] = nil
        progress[s.id] = nil
        saveProgress()
    }

    /// Clears the visible history (hidden / locked sources keep theirs, like continueWatching).
    func clearHistory() {
        publish()
        let visible = continueWatching
        guard !visible.isEmpty else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let maxVisibleMs = visible.map { Int64(($0.updatedAt.timeIntervalSince1970 * 1000.0).rounded()) }.max() ?? 0
        let clearTs = max(nowMs, maxVisibleMs + 1, progressMeta.clearedAt + 1)
        for p in visible {
            let psid = Self.portableSid(for: p.series)
            progressMeta.deleted[psid] = max(clearTs, (progressMeta.deleted[psid] ?? 0) + 1)
            progress[p.series.id] = nil
        }
        // Only advance global clearedAt when no hidden/locked items were preserved.
        if progress.isEmpty {
            progressMeta.clearedAt = clearTs
        }
        saveProgress()
    }

    /// Merges cloud watch history (e.g. from Hongguo account); manual sync (`restoreCleared: true`) restores cleared/deleted cloud entries.
    @discardableResult
    func mergeCloudWatchHistory(_ items: [WatchProgress], restoreCleared: Bool = false) -> Int {
        guard !items.isEmpty else { return 0 }
        publish()
        let incomingIds = Set(items.map { $0.series.id })
        let (merged, mergedMeta) = Self.mergeWatchHistory(
            localItems: progress,
            localMeta: progressMeta,
            incomingItems: Dictionary(items.map { ($0.series.id, $0) }, uniquingKeysWith: { a, b in b.updatedAt >= a.updatedAt ? b : a }),
            incomingMeta: WatchHistoryMeta(),
            preferIncomingSyntheticOrder: true,
            restoreCleared: restoreCleared
        )
        progress = merged
        progressMeta = mergedMeta
        saveProgress()
        return merged.keys.filter { incomingIds.contains($0) }.count
    }

    func isFavorite(_ s: HGSeries) -> Bool { allFavorites.contains { $0.id == s.id } }

    func toggleFavorite(_ s: HGSeries) {
        let psid = Self.portableSid(for: s)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let nowFavorite: Bool
        if isFavorite(s) {
            let prevAdded = favoritesMeta.added[psid] ?? 0
            allFavorites.removeAll { $0.id == s.id }
            favoritesMeta.added.removeValue(forKey: psid)
            favoritesMeta.deleted[psid] = max(nowMs, prevAdded + 1, (favoritesMeta.deleted[psid] ?? 0) + 1)
            nowFavorite = false
        } else {
            let prevDel = max(favoritesMeta.deleted[psid] ?? 0, favoritesMeta.clearedAt)
            allFavorites.insert(s, at: 0)
            favoritesMeta.added[psid] = max(nowMs, prevDel + 1)
            favoritesMeta.deleted.removeValue(forKey: psid)
            nowFavorite = true
        }
        saveFavoritesState()
        if let pid = s.source.pluginID {
            PluginAccountManager.shared.syncFavoriteAsync(pluginID: pid, seriesId: s.seriesId, favorite: nowFavorite)
        }
    }

    func removeFavorite(_ s: HGSeries) {
        let psid = Self.portableSid(for: s)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let prevAdded = favoritesMeta.added[psid] ?? 0
        allFavorites.removeAll { $0.id == s.id }
        favoritesMeta.added.removeValue(forKey: psid)
        favoritesMeta.deleted[psid] = max(nowMs, prevAdded + 1, (favoritesMeta.deleted[psid] ?? 0) + 1)
        saveFavoritesState()
        if let pid = s.source.pluginID {
            PluginAccountManager.shared.syncFavoriteAsync(pluginID: pid, seriesId: s.seriesId, favorite: false)
        }
    }

    /// Merges cloud favorites (e.g. from a logged-in plugin account); manual sync (`restoreCleared: true`) restores cleared/deleted cloud entries.
    @discardableResult
    func mergeCloudFavorites(_ items: [(series: HGSeries, updatedAtMs: Int64)], restoreCleared: Bool = false) -> Int {
        guard !items.isEmpty else { return 0 }
        var addedMap: [String: Int64] = [:]
        var seriesList: [HGSeries] = []
        for (idx, entry) in items.enumerated() {
            let ck = Self.portableSid(for: entry.series)
            let ts = Self.cloudHistoryTimestampMs(rawUpdatedAtMs: Double(entry.updatedAtMs), index: idx, total: items.count)
            if ts > (addedMap[ck] ?? 0) { addedMap[ck] = ts }
            seriesList.append(entry.series)
        }
        let incomingCanonicals = Set(seriesList.map { Self.portableSid(for: $0) })
        let (merged, mergedMeta) = Self.mergeFavorites(
            localItems: allFavorites,
            localMeta: favoritesMeta,
            incomingItems: seriesList,
            incomingMeta: FavoritesMeta(added: addedMap, deleted: [:], clearedAt: 0),
            restoreCleared: restoreCleared
        )
        allFavorites = merged
        favoritesMeta = mergedMeta
        saveFavoritesState()
        return merged.filter { incomingCanonicals.contains(Self.portableSid(for: $0)) }.count
    }

    func removeFavorites(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        for s in allFavorites where ids.contains(s.id) {
            let psid = Self.portableSid(for: s)
            let prevAdded = favoritesMeta.added[psid] ?? 0
            favoritesMeta.added.removeValue(forKey: psid)
            favoritesMeta.deleted[psid] = max(nowMs, prevAdded + 1, (favoritesMeta.deleted[psid] ?? 0) + 1)
        }
        allFavorites.removeAll { ids.contains($0.id) }
        saveFavoritesState()
    }

    func clearFavorites() {
        let visible = favorites
        let visibleIDs = Set(visible.map(\.id))
        guard !visibleIDs.isEmpty else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let maxAdded = favoritesMeta.added.values.max() ?? 0
        let clearTs = max(nowMs, maxAdded + 1, favoritesMeta.clearedAt + 1)
        for s in visible {
            let psid = Self.portableSid(for: s)
            favoritesMeta.added.removeValue(forKey: psid)
            favoritesMeta.deleted[psid] = max(clearTs, (favoritesMeta.deleted[psid] ?? 0) + 1)
        }
        allFavorites.removeAll { visibleIDs.contains($0.id) }
        if allFavorites.isEmpty {
            favoritesMeta.clearedAt = clearTs
        }
        saveFavoritesState()
    }

    // Keep the latest 500 deletions and recent plugin removals even when a single cleanup
    // exceeds that limit. Dropping part of a batch would let an older peer restore those titles.
    private nonisolated static func retainedDeletions(_ deleted: [String: Int64]) -> [String: Int64] {
        guard deleted.count > 500 else { return deleted }
        let cutoff = Int64(Date().timeIntervalSince1970 * 1000) - 180 * 86_400_000
        let threshold = deleted.values.sorted(by: >)[499]
        return deleted.filter { $0.value >= threshold || ($0.key.hasPrefix("plugin:") && $0.value >= cutoff) }
    }

    private func saveFavoritesState() {
        let active = Set(allFavorites.map { Self.portableSid(for: $0) })
        favoritesMeta.added = favoritesMeta.added.filter { active.contains($0.key) }
        favoritesMeta.deleted = Self.retainedDeletions(favoritesMeta.deleted)
        save(allFavorites, "stv.favorites")
        save(favoritesMeta, "stv.favoritesMeta")
    }

    func addSearch(_ q: String) {
        let t = q.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        searchHistory.removeAll { $0 == t }; searchHistory.insert(t, at: 0)
        searchHistory = Array(searchHistory.prefix(10))
        searchHistoryMeta.added[t] = now
        searchHistoryMeta.deleted.removeValue(forKey: t)
        trimSearchMeta()
        saveSearchState()
    }
    func removeSearch(_ q: String) {
        let t = q.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        searchHistory.removeAll { $0 == q || $0.trimmingCharacters(in: .whitespacesAndNewlines) == t }
        searchHistoryMeta.added.removeValue(forKey: q)
        searchHistoryMeta.added.removeValue(forKey: t)
        searchHistoryMeta.deleted[t] = now
        trimSearchMeta()
        saveSearchState()
    }
    func clearSearch() {
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        for item in searchHistory {
            let t = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { searchHistoryMeta.deleted[t] = now }
        }
        searchHistory = []
        searchHistoryMeta.added.removeAll()
        searchHistoryMeta.clearedAt = now
        trimSearchMeta()
        saveSearchState()
    }

    private func trimSearchMeta() {
        let active = Set(searchHistory)
        searchHistoryMeta.added = searchHistoryMeta.added.filter { active.contains($0.key) }
        if searchHistoryMeta.deleted.count > 100 {
            let keep = searchHistoryMeta.deleted.sorted { $0.value > $1.value }.prefix(100)
            searchHistoryMeta.deleted = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }

    private func saveSearchState() {
        save(searchHistory, "stv.searchHistory")
        save(searchHistoryMeta, "stv.searchHistoryMeta")
    }

    nonisolated static func mergeSearchHistory(
        localItems: [String],
        localMeta: SearchHistoryMeta,
        incomingItems: [String],
        incomingMeta: SearchHistoryMeta,
        limit: Int = 10
    ) -> ([String], SearchHistoryMeta) {
        let clearedAt = max(localMeta.clearedAt, incomingMeta.clearedAt)
        var deleted = localMeta.deleted
        for (k, v) in incomingMeta.deleted where v > (deleted[k] ?? 0) { deleted[k] = v }
        var added = localMeta.added
        for (k, v) in incomingMeta.added where v > (added[k] ?? 0) { added[k] = v }

        var seen = Set<String>()
        var candidates: [String] = []
        for raw in localItems + incomingItems {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && seen.insert(t).inserted { candidates.append(t) }
        }

        let alive = candidates.filter { term in
            let addedTs = added[term] ?? 0
            let deletedTs = deleted[term] ?? 0
            if deletedTs > 0 {
                return addedTs > deletedTs && addedTs > clearedAt
            } else if clearedAt > 0 {
                return addedTs > clearedAt
            } else {
                return true
            }
        }.sorted { (added[$0] ?? 0) > (added[$1] ?? 0) }
        let limited = Array(alive.prefix(limit))
        let aliveSet = Set(limited)
        let trimmedAdded = added.filter { aliveSet.contains($0.key) }
        let trimmedDeleted: [String: Int64] = deleted.count > 100
            ? Dictionary(uniqueKeysWithValues: deleted.sorted { $0.value > $1.value }.prefix(100).map { ($0.key, $0.value) })
            : deleted
        return (limited, SearchHistoryMeta(added: trimmedAdded, deleted: trimmedDeleted, clearedAt: clearedAt))
    }

    func reloadFromDefaults() {
        writes += 1
        persistTask?.cancel()
        persistTask = nil
        live.removeAll()
        progress = load("stv.progress") ?? [:]
        progressMeta = load("stv.progressMeta") ?? WatchHistoryMeta()
        allFavorites = load("stv.favorites") ?? []
        favoritesMeta = load("stv.favoritesMeta") ?? FavoritesMeta()
        searchHistory = load("stv.searchHistory") ?? []
        searchHistoryMeta = load("stv.searchHistoryMeta") ?? SearchHistoryMeta()
    }

    /// Test helper: clears local library data AND deletion tombstones to simulate a genuine fresh install.
    func resetAllForFreshInstallTest() {
        writes += 1
        persistTask?.cancel()
        persistTask = nil
        live.removeAll()
        progress = [:]
        progressMeta = WatchHistoryMeta()
        allFavorites = []
        favoritesMeta = FavoritesMeta()
        searchHistory = []
        searchHistoryMeta = SearchHistoryMeta()
        for k in ["stv.progress", "stv.progressMeta", "stv.favorites", "stv.favoritesMeta", "stv.searchHistory", "stv.searchHistoryMeta"] {
            d.removeObject(forKey: k)
        }
    }

    // MARK: Canonical Cross-Platform SID & LWW Tombstone Mergers

    private nonisolated static func encodeBase64URL(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private nonisolated static func decodeBase64URL(_ s: String) -> String? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b.count % 4
        if rem > 0 { b += String(repeating: "=", count: 4 - rem) }
        guard let d = Data(base64Encoded: b) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    nonisolated static func portableSid(for series: HGSeries) -> String {
        let src = series.source
        if src == .hongguo { return series.seriesId }
        if let p = src.pluginID { return "plugin:\(p):\(encodeBase64URL(series.seriesId))" }
        if src == .huangguo { return "huangguo:\(series.seriesId.replacingOccurrences(of: "/", with: "~"))" }
        if src == .telegram {
            let slashParts = series.seriesId.split(separator: "/").map(String.init)
            if slashParts.count == 3, Int(slashParts[1]) != nil, Int(slashParts[2]) != nil {
                return "tg:\(slashParts[0]):\(slashParts[1]):\(slashParts[2])"
            }
            return "tg:\(series.seriesId)"
        }
        return "\(src.rawValue):\(series.seriesId)"
    }

    nonisolated static func normalizePortableSid(_ sid: String) -> String {
        if sid.hasPrefix("hg:") {
            return "huangguo:" + String(sid.dropFirst(3)).replacingOccurrences(of: "/", with: "~")
        }
        if sid.hasPrefix("tg:") {
            let rest = String(sid.dropFirst(3))
            let slashParts = rest.split(separator: "/").map(String.init)
            if slashParts.count == 3, Int(slashParts[1]) != nil, Int(slashParts[2]) != nil {
                return "tg:\(slashParts[0]):\(slashParts[1]):\(slashParts[2])"
            }
        }
        return sid
    }

    nonisolated static func parsePortableSid(_ sid: String) -> (DramaSource, String) {
        if sid.hasPrefix("cms:") {
            let rest = String(sid.dropFirst(4))
            if let i = rest.firstIndex(of: ":") {
                let k = String(rest[..<i])
                let id = String(rest[rest.index(after: i)...]).components(separatedBy: "#").first ?? ""
                if let legacy = DramaSource(rawValue: "cms.\(k)") { return (legacy, id) }
            }
        } else if sid.hasPrefix("plugin:") {
            let parts = sid.split(separator: ":", maxSplits: 2).map(String.init)
            if parts.count == 3, let decoded = decodeBase64URL(parts[2]) {
                return (.plugin(parts[1]), decoded)
            }
        } else if sid.hasPrefix("tvb:") {
            let rest = String(sid.dropFirst(4))
            if let i = rest.firstIndex(of: ":") {
                let uid = String(rest[..<i])
                if let legacy = DramaSource(rawValue: "tvb.\(uid)") {
                    return (legacy, String(rest[rest.index(after: i)...]))
                }
            }
        } else if sid.hasPrefix("tvl:") {
            let uid = String(sid.dropFirst(4))
            if let legacy = DramaSource(rawValue: "tvl.\(uid)") { return (legacy, uid) }
        } else if sid.hasPrefix("huangguo:") {
            return (.huangguo, String(sid.dropFirst(9)).replacingOccurrences(of: "~", with: "/"))
        } else if sid.hasPrefix("hg:") {
            return (.huangguo, String(sid.dropFirst(3)).replacingOccurrences(of: "~", with: "/"))
        } else if sid.hasPrefix("tg:") {
            let rest = String(sid.dropFirst(3))
            let colonParts = rest.split(separator: ":").map(String.init)
            if colonParts.count == 3, Int(colonParts[1]) != nil, Int(colonParts[2]) != nil {
                return (.telegram, "\(colonParts[0])/\(colonParts[1])/\(colonParts[2])")
            }
            return (.telegram, rest)
        }
        return (.hongguo, sid)
    }

    nonisolated static let syntheticCloudTimestampMaxMs: Int64 = 999

    nonisolated static func cloudHistoryTimestampMs(rawUpdatedAtMs: Double, index: Int, total: Int) -> Int64 {
        if rawUpdatedAtMs > 1_000_000_000_000 { return Int64(rawUpdatedAtMs.rounded()) }
        if rawUpdatedAtMs > 1_000_000_000 { return Int64((rawUpdatedAtMs * 1000.0).rounded()) }
        if rawUpdatedAtMs > 0 { return Int64(rawUpdatedAtMs.rounded()) }
        let cappedTotal = min(max(total, 1), Int(syntheticCloudTimestampMaxMs))
        return Int64(max(1, cappedTotal - index))
    }

    nonisolated static func cloudHistoryDate(rawUpdatedAtMs: Double, index: Int, total: Int) -> Date {
        Date(timeIntervalSince1970: Double(cloudHistoryTimestampMs(rawUpdatedAtMs: rawUpdatedAtMs, index: index, total: total)) / 1000.0)
    }

    nonisolated static func mergeWatchHistory(
        localItems: [String: WatchProgress],
        localMeta: WatchHistoryMeta,
        incomingItems: [String: WatchProgress],
        incomingMeta: WatchHistoryMeta,
        preferIncomingSyntheticOrder: Bool = false,
        restoreCleared: Bool = false
    ) -> ([String: WatchProgress], WatchHistoryMeta) {
        let clearedAt = max(localMeta.clearedAt, incomingMeta.clearedAt)
        var deleted: [String: Int64] = [:]
        for (k, v) in localMeta.deleted {
            let nk = normalizePortableSid(k)
            if v > (deleted[nk] ?? 0) { deleted[nk] = v }
        }
        for (k, v) in incomingMeta.deleted {
            let nk = normalizePortableSid(k)
            if v > (deleted[nk] ?? 0) { deleted[nk] = v }
        }

        // Combine local + incoming by canonical sid, keeping newest updatedAt while preserving rich
        // local title/cover metadata whenever a cloud/backup entry only carries an ID fallback or blank cover.
        func mergeProgressMetadata(_ winner: WatchProgress, fallback other: WatchProgress) -> WatchProgress {
            var out = winner
            let winTitle = out.series.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let othTitle = other.series.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let winIsPlaceholder = winTitle.isEmpty || winTitle == out.series.seriesId
            let othIsPlaceholder = othTitle.isEmpty || othTitle == other.series.seriesId
            if winIsPlaceholder && !othIsPlaceholder { out.series.title = other.series.title }
            if out.series.cover.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !other.series.cover.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.series.cover = other.series.cover
            }
            if out.series.episodeCount == 0 && other.series.episodeCount > 0 {
                out.series.episodeCount = other.series.episodeCount
            }
            return out
        }

        var combinedByCanonical: [String: WatchProgress] = [:]
        var aliveLocalCanonical: Set<String> = []
        for item in localItems.values {
            let ck = portableSid(for: item.series)
            aliveLocalCanonical.insert(ck)
            if let prev = combinedByCanonical[ck] {
                combinedByCanonical[ck] = item.updatedAt > prev.updatedAt
                    ? mergeProgressMetadata(item, fallback: prev)
                    : mergeProgressMetadata(prev, fallback: item)
            } else {
                combinedByCanonical[ck] = item
            }
        }
        var suppressedRestores: [(String, WatchProgress)] = []
        var restoreFloor = clearedAt
        for item in incomingItems.values {
            let ck = portableSid(for: item.series)
            let itemMs = Int64((item.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
            let delTs = max(deleted[ck] ?? 0, clearedAt)
            if restoreCleared && combinedByCanonical[ck] == nil && delTs > 0 && itemMs <= delTs {
                suppressedRestores.append((ck, item))
                if delTs > restoreFloor { restoreFloor = delTs }
                continue
            }
            if let prev = combinedByCanonical[ck] {
                let prevMs = Int64((prev.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
                let incomingWins = (preferIncomingSyntheticOrder &&
                    (1...syntheticCloudTimestampMaxMs).contains(prevMs) &&
                    (1...syntheticCloudTimestampMaxMs).contains(itemMs))
                    ? true
                    : (item.updatedAt >= prev.updatedAt)
                combinedByCanonical[ck] = incomingWins
                    ? mergeProgressMetadata(item, fallback: prev)
                    : mergeProgressMetadata(prev, fallback: item)
            } else {
                combinedByCanonical[ck] = item
            }
        }
        if !suppressedRestores.isEmpty {
            let ordered = suppressedRestores.sorted { a, b in
                if a.1.updatedAt != b.1.updatedAt { return a.1.updatedAt > b.1.updatedAt }
                return a.0 < b.0
            }
            let count = Int64(ordered.count)
            let maxLifted = restoreFloor + count
            for ck in aliveLocalCanonical {
                guard var cur = combinedByCanonical[ck] else { continue }
                let curMs = Int64((cur.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
                if curMs > clearedAt && curMs <= maxLifted {
                    cur.updatedAt = Date(timeIntervalSince1970: Double(curMs + count) / 1000.0)
                    combinedByCanonical[ck] = cur
                }
            }
            for (idx, pair) in ordered.enumerated() {
                var lifted = pair.1
                let liftedMs = restoreFloor + (count - Int64(idx))
                lifted.updatedAt = Date(timeIntervalSince1970: Double(liftedMs) / 1000.0)
                if let prev = combinedByCanonical[pair.0] {
                    combinedByCanonical[pair.0] = mergeProgressMetadata(lifted, fallback: prev)
                } else {
                    combinedByCanonical[pair.0] = lifted
                }
                deleted.removeValue(forKey: pair.0)
            }
        }

        var alive: [String: WatchProgress] = [:]
        for (ck, item) in combinedByCanonical {
            let itemMs = Int64((item.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
            let delTs = max(deleted[ck] ?? 0, clearedAt)
            if delTs > 0 {
                if itemMs > delTs {
                    alive[item.series.id] = item
                    if let d = deleted[ck], itemMs > d { deleted.removeValue(forKey: ck) }
                }
            } else {
                alive[item.series.id] = item
            }
        }

        let trimmedDeleted = retainedDeletions(deleted)
        return (alive, WatchHistoryMeta(deleted: trimmedDeleted, clearedAt: clearedAt))
    }

    nonisolated static func mergeFavorites(
        localItems: [HGSeries],
        localMeta: FavoritesMeta,
        incomingItems: [HGSeries],
        incomingMeta: FavoritesMeta,
        restoreCleared: Bool = false
    ) -> ([HGSeries], FavoritesMeta) {
        let clearedAt = max(localMeta.clearedAt, incomingMeta.clearedAt)
        var added: [String: Int64] = [:]
        for (k, v) in localMeta.added {
            let nk = normalizePortableSid(k)
            if v > (added[nk] ?? 0) { added[nk] = v }
        }
        for (k, v) in incomingMeta.added {
            let nk = normalizePortableSid(k)
            if v > (added[nk] ?? 0) { added[nk] = v }
        }
        var deleted: [String: Int64] = [:]
        for (k, v) in localMeta.deleted {
            let nk = normalizePortableSid(k)
            if v > (deleted[nk] ?? 0) { deleted[nk] = v }
        }
        for (k, v) in incomingMeta.deleted {
            let nk = normalizePortableSid(k)
            if v > (deleted[nk] ?? 0) { deleted[nk] = v }
        }

        let aliveLocalCanonicals = Set(localItems.map { portableSid(for: $0) })
        let incomingCanonicals = Set(incomingItems.map { portableSid(for: $0) })

        var byCanonical: [String: HGSeries] = [:]
        var order: [String] = []
        for s in incomingItems + localItems {
            let ck = portableSid(for: s)
            if byCanonical[ck] == nil {
                byCanonical[ck] = s
                order.append(ck)
            } else if let cur = byCanonical[ck], cur.cover.isEmpty && !s.cover.isEmpty {
                byCanonical[ck] = s
            }
        }

        var aliveKeys: [String] = []
        var suppressedRestores: [(String, Int64)] = []
        var restoreFloor = clearedAt
        for ck in order {
            let addTs = added[ck] ?? 0
            let delTs = deleted[ck] ?? 0
            let effectiveDelTs = max(delTs, clearedAt)
            let alive: Bool
            if delTs > 0 {
                alive = addTs > delTs && addTs > clearedAt
            } else if clearedAt > 0 {
                alive = addTs > clearedAt
            } else {
                alive = true
            }
            if alive {
                aliveKeys.append(ck)
                if let d = deleted[ck], addTs > d { deleted.removeValue(forKey: ck) }
            } else if restoreCleared && incomingCanonicals.contains(ck) && !aliveLocalCanonicals.contains(ck) && effectiveDelTs > 0 {
                suppressedRestores.append((ck, addTs))
                if effectiveDelTs > restoreFloor { restoreFloor = effectiveDelTs }
            }
        }
        if !suppressedRestores.isEmpty {
            let ordered = suppressedRestores.sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0 < b.0
            }
            let count = Int64(ordered.count)
            let maxLifted = restoreFloor + count
            for ck in aliveLocalCanonicals {
                if let curTs = added[ck], curTs > clearedAt && curTs <= maxLifted {
                    added[ck] = curTs + count
                }
            }
            for (idx, pair) in ordered.enumerated() {
                added[pair.0] = restoreFloor + (count - Int64(idx))
                deleted.removeValue(forKey: pair.0)
                aliveKeys.append(pair.0)
            }
        }
        aliveKeys.sort { (added[$0] ?? 0) > (added[$1] ?? 0) }
        let outList = aliveKeys.compactMap { byCanonical[$0] }
        let aliveSet = Set(aliveKeys)
        let trimmedAdded = added.filter { aliveSet.contains($0.key) }
        let trimmedDeleted = retainedDeletions(deleted)
        return (outList, FavoritesMeta(added: trimmedAdded, deleted: trimmedDeleted, clearedAt: clearedAt))
    }

    private func load<T: Decodable>(_ k: String) -> T? { d.data(forKey: k).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
    private func save<T: Encodable>(_ v: T, _ k: String) { if let data = try? JSONEncoder().encode(v) { d.set(data, forKey: k) } }
}

/// Local release-date reminder scheduler for upcoming / reserved series (e.g. Hongguo next season).
/// Uses `UNUserNotificationCenter` local calendar triggers — works reliably on free sideloaded / self-signed
/// iOS builds without APNs entitlements or any push server.
@MainActor
final class UpcomingNotifier: ObservableObject {
    struct Entry: Codable, Hashable, Identifiable {
        let seriesId: String
        let title: String
        let releaseTime: Int
        var id: String { seriesId }
    }

    static let shared = UpcomingNotifier()
    private let storageKey = "stv.upcoming.reservations"
    private let notifPrefix = "stv.upcoming."
    @Published private(set) var entries: [String: Entry] = [:]

    private init() {
        if let d = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: d) {
            entries = decoded
        }
    }

    func isReserved(_ seriesId: String) -> Bool {
        entries[seriesId] != nil
    }

    /// Saves the reservation locally and schedules a local notification on the scheduled release date.
    /// Returns a user-facing status hint describing whether the local reminder was armed.
    @discardableResult
    func reserve(series: HGSeries, releaseTime: Int) async -> String {
        let entry = Entry(seriesId: series.id, title: series.title, releaseTime: releaseTime)
        entries[series.id] = entry
        persist()

        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else {
            return "已加入书架预约（未开启通知权限，可在系统设置中开启）"
        }

        let now = Int(Date().timeIntervalSince1970)
        guard releaseTime > now else {
            return "已加入书架预约，上线后可直接在收藏中观看"
        }

        let fireDate = Self.preferredFireDate(for: releaseTime)
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let content = UNMutableNotificationContent()
        content.title = "预约剧集上线提醒"
        content.body = "《\(series.title)》预计今日上线，点击查看更新"
        content.sound = .default
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let req = UNNotificationRequest(identifier: notifPrefix + series.id, content: content, trigger: trigger)
        center.removePendingNotificationRequests(withIdentifiers: [notifPrefix + series.id])
        try? await center.add(req)

        let m = comps.month ?? 0
        let d = comps.day ?? 0
        return "已预约并同步书架，将在 \(m) 月 \(d) 日上线当天提醒你"
    }

    func cancel(_ seriesId: String) {
        entries.removeValue(forKey: seriesId)
        persist()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [notifPrefix + seriesId])
    }

    private static func preferredFireDate(for releaseTime: Int) -> Date {
        let raw = Date(timeIntervalSince1970: TimeInterval(releaseTime))
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: raw)
        // If upstream only gave midnight (00:00), nudge to 10:00 AM local time so it doesn't wake the user.
        if (comps.hour ?? 0) == 0 && (comps.minute ?? 0) == 0 {
            comps.hour = 10
            comps.minute = 0
            if let nudged = cal.date(from: comps), nudged > Date() {
                return nudged
            }
        }
        return raw
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(d, forKey: storageKey)
        }
    }
}
