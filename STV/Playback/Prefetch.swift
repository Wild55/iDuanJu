import Foundation

/// Desensitised seek/prefetch diagnostics, same `[STV]` NSLog channel the proxy already uses
/// (DEBUG only, like the existing proxy request log). Callers pass host+path, never the query
/// string, so per-segment CDN tokens stay out of the log.
func stvDiag(_ message: @autoclosure () -> String) {
    #if DEBUG
    NSLog("%@", "[STV] \(message())")
    #endif
}

/// Host+path of an upstream URL for diagnostics (query — where segment tokens live — dropped).
func stvDiagTarget(_ url: URL) -> String { "\(url.host ?? "?")\(url.path)" }

/// Bodies that must never enter the segment cache: empty, or an HTML/JSON/text error page a CDN
/// served with HTTP 200. Caching one poisons that position — every replay stalls on the same bytes.
func stvIsCacheableSegment(_ data: Data, mime: String?, strictText: Bool = true) -> Bool {
    guard !data.isEmpty else { return false }
    guard let mime = mime?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces),
          !mime.isEmpty else { return true }
    if mime == "text/html" || mime == "application/xhtml+xml" || mime == "application/json" { return false }
    // Relayed segments are only kept out of the cache when served as text; the complete-fetch
    // path also serves the player directly, where a text/plain segment must not become an error.
    if strictText, mime.hasPrefix("text/") { return false }
    return true
}

/// Byte-budget pre-buffering for long-video (adult) sources.
/// AVPlayer's `preferredForwardBufferDuration` is time-based and capped by the system, so we pre-download
/// on our side instead: the loopback proxy (`LocalHLSProxy`) serves HLS segments / MP4 ranges from a disk
/// cache and a per-stream prefetcher fills that cache ahead of the playhead until the configured bytes.
enum BufferSettings {
    static let options = [0, 128, 256, 500, 1000]
    static let key = "stv.buffer.longVideoMB"
    /// Long-video sources default to 128 MB to keep radio / thermal draw moderate. 短剧 keep local next-episode warm-up.
    static var megabytes: Int {
        get { UserDefaults.standard.object(forKey: key) as? Int ?? 128 }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    static func budget(for source: DramaSource) -> Int { (source.isLongVideo && !source.isLivePlugin) ? megabytes * 1_048_576 : 0 }
    static func label(_ mb: Int) -> String { mb == 0 ? "关" : "\(mb)MB" }
    /// Total on-disk cap across streams (LRU), and the free-space floor below which we stop and purge.
    static let cacheCap: Int64 = 2 * 1_073_741_824
    static let lowStorage: Int64 = 1_073_741_824
    static let concurrency = 2
    static let mp4Chunk = 2 * 1_048_576
}

/// One prefetchable unit: an HLS media segment, or a fixed-size byte chunk of an MP4.
struct PrefetchUnit: Hashable {
    let key: String
    let url: URL
    /// Byte range for MP4 chunks (inclusive); nil for whole HLS segments.
    let range: ClosedRange<Int>?
    let start: Double
    let duration: Double
}

enum HLSMedia {
    /// Media-playlist segments (absolute URLs) with start times; nil for a master playlist.
    static func parse(_ text: String, base: URL) -> [PrefetchUnit]? {
        var out: [PrefetchUnit] = [], pending: Double?, t = 0.0
        var byteRange: (len: Int, off: Int?)?, lastEnd: [String: Int] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.uppercased().hasPrefix("#EXTINF:") {
                let d = Double(line.dropFirst(8).split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
                pending = d.isFinite ? d : 0
            } else if line.uppercased().hasPrefix("#EXT-X-BYTERANGE:") {
                let p = line.dropFirst(17).split(separator: "@")
                if let len = p.first.flatMap({ Int($0) }), len > 0 { byteRange = (len, p.count > 1 ? Int(p[1]) : nil) }
            } else if !line.isEmpty, !line.hasPrefix("#"), let d = pending,
                      let u = URL(string: line, relativeTo: base)?.absoluteURL {
                var range: ClosedRange<Int>?
                if let br = byteRange, case let off = br.off ?? lastEnd[u.absoluteString] ?? 0, off >= 0, br.len <= Int.max - off {
                    range = off...(off + br.len - 1); lastEnd[u.absoluteString] = off + br.len
                }
                out.append(PrefetchUnit(key: PrefetchStore.key(u.absoluteString + (range.map { "#\($0.lowerBound)-\($0.upperBound)" } ?? "")),
                                        url: u, range: range, start: t, duration: d))
                t += d; pending = nil; byteRange = nil
            }
        }
        return out.isEmpty ? nil : out
    }
}

/// Pure scheduling: which units to fetch next so the bytes *ahead of the playhead* reach the budget.
enum PrefetchPlanner {
    static func startIndex(_ units: [PrefetchUnit], time: Double) -> Int {
        guard !units.isEmpty else { return 0 }
        if let i = units.lastIndex(where: { $0.start <= time + 0.001 }) { return i }
        return 0
    }

    /// - sizes: bytes of units already cached (by index). inFlight: indices being downloaded.
    /// - estimate: expected bytes for a unit not yet seen (average of known sizes, or a default).
    static func next(start: Int, count: Int, sizes: [Int: Int], inFlight: Set<Int>,
                     budget: Int, concurrency: Int, estimate: Int, skip: Set<Int> = []) -> [Int] {
        guard budget > 0, start < count else { return [] }
        var ahead = sizes.filter { $0.key >= start }.reduce(0) { $0 + $1.value }
        ahead += inFlight.filter { $0 >= start }.count * max(1, estimate)
        var slots = concurrency - inFlight.count
        var picks: [Int] = []
        var i = start
        while i < count, slots > 0, ahead < budget {
            if sizes[i] == nil, !inFlight.contains(i), !skip.contains(i) {
                picks.append(i); slots -= 1; ahead += max(1, estimate)
            }
            i += 1
        }
        return picks
    }

    /// Bytes cached at/after `start`, and the playback time reached by the contiguous cached run.
    static func status(_ units: [PrefetchUnit], start: Int, sizes: [Int: Int]) -> (bytes: Int, until: Double) {
        let bytes = sizes.filter { $0.key >= start }.reduce(0) { $0 + $1.value }
        var until = units.indices.contains(start) ? units[start].start : 0
        var i = start
        while units.indices.contains(i), sizes[i] != nil { until = units[i].start + units[i].duration; i += 1 }
        return (bytes, until)
    }
}

/// Disk cache: Caches/stv-prefetch/<token>/<key>. LRU by modification date across all streams.
final class PrefetchStore: @unchecked Sendable {
    static let shared = PrefetchStore()
    let root: URL
    private let fm = FileManager.default
    private let lock = NSLock()

    init(root: URL? = nil) {
        self.root = root ?? fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("stv-prefetch", isDirectory: true)
        try? fm.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    static func key(_ s: String) -> String {
        // FNV-1a 64 — stable, filename-safe.
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    private func file(_ token: String, _ key: String) -> URL { root.appendingPathComponent(token).appendingPathComponent(key) }

    func get(_ token: String, _ key: String) -> Data? {
        let f = file(token, key)
        guard let d = try? Data(contentsOf: f), !d.isEmpty else {
            // An empty file is a poisoned entry, not a hit: drop it so the segment is refetched.
            try? fm.removeItem(at: f)
            return nil
        }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: f.path)
        return d
    }

    func put(_ token: String, _ key: String, _ data: Data) {
        guard !data.isEmpty else { return }
        let dir = root.appendingPathComponent(token)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: file(token, key), options: .atomic)
    }

    func remove(_ token: String) { try? fm.removeItem(at: root.appendingPathComponent(token)) }

    func clearAll() {
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func files() -> [(url: URL, size: Int64, date: Date)] {
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]) else { return [] }
        var out: [(URL, Int64, Date)] = []
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
            out.append((u, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast))
        }
        return out
    }

    func totalBytes() -> Int64 { files().reduce(0) { $0 + $1.size } }

    /// Least-recently-used files go first until the total is under `cap`. Returns bytes removed.
    @discardableResult func trim(to cap: Int64) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        var all = files()
        var total = all.reduce(0) { $0 + $1.size }
        guard total > cap else { return 0 }
        all.sort { $0.date < $1.date }
        var removed: Int64 = 0
        for f in all where total > cap {
            try? fm.removeItem(at: f.url); total -= f.size; removed += f.size
        }
        return removed
    }

    private var lastTrim = Date.distantPast
    /// `trim` walks the whole cache directory: once per finished segment was constant disk work while playing.
    func trimIfDue(to cap: Int64, every interval: TimeInterval = 20) {
        lock.lock()
        let due = Date().timeIntervalSince(lastTrim) > interval
        if due { lastTrim = Date() }
        lock.unlock()
        if due { trim(to: cap) }
    }

    nonisolated(unsafe) private static var freeSample: (at: Date, bytes: Int64)?
    nonisolated(unsafe) private static var sampling = false
    private static let freeLock = NSLock()
    private static let background = DispatchQueue(label: "stv.prefetch.disk", qos: .utility)
    /// `freeSpace()` with a 15 s memory. Callers may be on the main thread: the slow volume query runs behind them.
    static func recentFreeSpace() -> Int64 {
        freeLock.lock(); defer { freeLock.unlock() }
        let known = freeSample
        if !sampling, known.map({ Date().timeIntervalSince($0.at) >= 15 }) ?? true {
            sampling = true
            background.async {
                let now = freeSpace()
                freeLock.lock(); freeSample = (Date(), now); sampling = false; freeLock.unlock()
            }
        }
        return known?.bytes ?? .max
    }

    func trimLater(to cap: Int64) { Self.background.async { self.trim(to: cap) } }

    static func freeSpace() -> Int64 {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let v = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? .max
    }
}

/// Per-stream prefetcher. Units are set when the proxy serves the media playlist (HLS) or learns the
/// MP4 length; `position` follows the playhead (seek → restart from the new unit).
final class Prefetcher: @unchecked Sendable {
    let token: String
    let budget: Int
    private let headers: [String: String]
    private let store: PrefetchStore
    private let fetch: @Sendable (PrefetchUnit, [String: String]) async throws -> Data
    /// Opens a whole-segment download that can be followed while it runs (nil: units are only served complete).
    private let open: (@Sendable (PrefetchUnit, [String: String]) -> SegmentFeed)?
    /// Opens the same download as a player-urgent request (short idle timeout, top task priority).
    private let openUrgent: (@Sendable (PrefetchUnit, [String: String]) -> SegmentFeed)?
    private var feeds: [String: SegmentFeed] = [:]
    private let lock = NSLock()
    private var units: [PrefetchUnit] = []
    private var index: [String: Int] = [:]
    private var sizes: [Int: Int] = [:]
    /// Pump tasks carry an identity: a cancelled task's late `finish` must not clear the record
    /// (or count a failure, or pump) for the task that replaced it at the same index.
    private var inFlight: [Int: (id: UUID, task: Task<Data, Error>)] = [:]
    private var start = 0
    /// Last playhead position (seconds), so a fresh unit list re-aims prefetch at the playhead.
    private var position: Double = 0
    private var stopped = false
    private var paused = false
    /// Urgent-exclusive state (seek target): while set, `pump()` starts no bulk prefetch, so the
    /// segment the player is waiting on does not share a slow CDN with 1–2 prefetch downloads.
    /// Released on the relay's first byte, and always by `urgentUntil` so prefetch cannot starve.
    private var urgentKey: String?
    private var urgentUntil: Date?
    private var urgentGeneration = 0
    private var urgentTimer: Task<Void, Never>?
    private let urgentExclusiveSeconds: TimeInterval
    /// Units that failed twice are skipped (no hot retry loop on a dead CDN node).
    private var failures: [Int: Int] = [:]
    private(set) var lowStorage = false
    var fetchedBytes: Int { lock.withLock { sizes.values.reduce(0, +) } }
    var cacheHits = 0

    init(token: String, budget: Int, headers: [String: String], store: PrefetchStore = .shared,
         open: (@Sendable (PrefetchUnit, [String: String]) -> SegmentFeed)? = nil,
         openUrgent: (@Sendable (PrefetchUnit, [String: String]) -> SegmentFeed)? = nil,
         urgentExclusiveSeconds: TimeInterval = 9,
         fetch: @escaping @Sendable (PrefetchUnit, [String: String]) async throws -> Data) {
        self.token = token; self.budget = budget; self.headers = headers; self.store = store
        self.open = open; self.openUrgent = openUrgent; self.urgentExclusiveSeconds = urgentExclusiveSeconds
        self.fetch = fetch
    }

    var inFlightCount: Int { lock.withLock { inFlight.count } }
    var urgentActive: Bool { lock.withLock { urgentUntil.map { $0 > Date() } ?? false } }
    func failureCount(_ i: Int) -> Int { lock.withLock { failures[i] ?? 0 } }

    func setUnits(_ new: [PrefetchUnit]) {
        lock.lock()
        if new.map(\.key) != units.map(\.key) {
            inFlight.values.forEach { $0.task.cancel() }; inFlight = [:]
            units = new
            index = Dictionary(new.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { a, _ in a })
            sizes = [:]
            // A new unit list (variant switch, re-resolved playlist) starts clean: failures from
            // the old list must not skip units in this one, feeds for units that no longer exist
            // are dropped, and prefetch re-aims at the current playhead instead of a stale index.
            failures = [:]
            for key in Array(feeds.keys) where index[key] == nil {
                feeds[key]?.cancelIfUnread()
                feeds[key] = nil
            }
            if new.allSatisfy({ $0.range == nil }) {
                start = PrefetchPlanner.startIndex(new, time: position)
            } else if start >= new.count {
                start = 0   // MP4 chunk units: `position` is seconds, not a chunk index
            }
            clearUrgentLocked()
        }
        lock.unlock()
        pump()
    }

    func setPosition(_ seconds: Double) {
        lock.lock()
        position = seconds
        let s = PrefetchPlanner.startIndex(units, time: seconds)
        let old = start
        let changed = s != start
        start = s
        if changed { // seek: drop downloads outside the new playhead window (both backward and forward jumps)
            for i in Array(inFlight.keys) where i < s || i >= s + BufferSettings.concurrency {
                inFlight[i]?.task.cancel(); inFlight[i] = nil
                if units.indices.contains(i) { feeds[units[i].key]?.cancelIfUnread() }
            }
            // A jump (not the playhead crossing into the next segment) is a seek: give the target
            // segment the CDN to itself until its first byte lands, and stop relays still pulling
            // segments outside the target window — they would otherwise download whole old
            // segments in the background. Index-miss feeds (renditions, unknown keys) are kept.
            // MP4 chunk streams do not enter the exclusive state.
            let isJump = s < old || s > old + 1
            if isJump, units.allSatisfy({ $0.range == nil }) {
                beginUrgentLocked(key: nil)
                cancelStaleRelaysLocked(around: s)
                stvDiag("seek pos=\(Int(seconds))s unit \(old)->\(s) exclusive pumpInFlight=\(inFlight.count)")
            }
        }
        lock.unlock()
        pump()
    }

    /// `lock` is held. Force-cancel feeds a relay is still reading outside `[s-1, s+2]`; pump-only
    /// feeds are left to the urgent/pump cancellation paths so prefetch ahead is not thrown away.
    private func cancelStaleRelaysLocked(around s: Int) {
        for (key, feed) in Array(feeds) {
            guard let i = index[key], i < s - 1 || i > s + 2, feed.hasReaders else { continue }
            feed.forceCancelForSeek()
            feeds[key] = nil
            stvDiag("seek cancel stale relay unit=\(i) target=\(s)")
        }
    }

    /// `lock` is held. Enter/refresh the urgent-exclusive state and arm its anti-starvation expiry.
    private func beginUrgentLocked(key: String?) {
        urgentKey = key
        urgentUntil = Date().addingTimeInterval(urgentExclusiveSeconds)
        urgentGeneration += 1
        let generation = urgentGeneration
        urgentTimer?.cancel()
        urgentTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, self?.urgentExclusiveSeconds ?? 9) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            let expired: Bool = self.lock.withLock {
                guard self.urgentGeneration == generation, let until = self.urgentUntil, until <= Date() else { return false }
                self.urgentKey = nil; self.urgentUntil = nil; self.urgentTimer = nil
                return true
            }
            if expired {
                stvDiag("urgent exclusive expired, pump resumes inFlight=\(self.inFlightCount)")
                self.pump()
            }
        }
    }

    /// `lock` is held.
    private func clearUrgentLocked() {
        urgentKey = nil
        urgentUntil = nil
        urgentGeneration += 1
        urgentTimer?.cancel()
        urgentTimer = nil
    }

    /// The player is waiting on this segment now (relay first byte / relay end releases it).
    /// Also used for player requests that bypass `follow` (Range slices) so bulk prefetch still
    /// yields. Cancels pump work except the target unit itself; an index miss cancels all pump.
    func noteUrgentPlayerRequest(key: String) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        beginUrgentLocked(key: key)
        let target = index[key]
        for i in Array(inFlight.keys) where i != target {
            inFlight[i]?.task.cancel(); inFlight[i] = nil
            if units.indices.contains(i), units[i].key != key { feeds[units[i].key]?.cancelIfUnread() }
        }
        lock.unlock()
        stvDiag("urgent player request key=\(key.prefix(8)) index=\(target.map(String.init) ?? "miss")")
    }

    /// Relay first byte (or relay end): the seek target is flowing, bulk prefetch may resume.
    /// A newer urgent request for a different segment supersedes this release.
    func endUrgentExclusive(for key: String) {
        lock.lock()
        let mine = urgentUntil != nil && (urgentKey == nil || urgentKey == key)
        if mine { clearUrgentLocked() }
        lock.unlock()
        if mine {
            stvDiag("urgent exclusive released key=\(key.prefix(8))")
            pump()
        }
    }

    func setPaused(_ value: Bool) {
        lock.lock()
        guard paused != value else { lock.unlock(); return }
        paused = value
        if value {
            for i in Array(inFlight.keys) {
                inFlight[i]?.task.cancel(); inFlight[i] = nil
                if units.indices.contains(i) { feeds[units[i].key]?.cancelIfUnread() }
            }
            lock.unlock()
            return
        }
        lock.unlock()
        pump()
    }

    func stop() {
        lock.lock()
        stopped = true
        clearUrgentLocked()
        inFlight.values.forEach { $0.task.cancel() }; inFlight = [:]
        let running = feeds.values
        feeds = [:]
        lock.unlock()
        running.forEach { $0.cancel() }
    }

    /// Evicts a failed in-flight feed immediately so a retry opens a fresh upstream request instead of re-joining it.
    func dropFeed(for key: String, _ feed: SegmentFeed) {
        lock.lock()
        if feeds[key] === feed { feeds[key] = nil }
        lock.unlock()
    }

    /// Cancels a `follow` feed if no player connection is still reading it and no active prefetch task owns it.
    func releaseFollow(_ unit: PrefetchUnit, _ feed: SegmentFeed) {
        let shouldCancel: Bool = lock.withLock {
            guard feeds[unit.key] === feed else { return false }
            if let i = index[unit.key], inFlight[i] != nil { return false }
            return true
        }
        if shouldCancel {
            feed.cancelIfUnread()
        }
    }

    /// Joins (or starts) the download of a whole segment so its bytes can be relayed as they arrive.
    func follow(_ unit: PrefetchUnit, urgent: Bool = false) -> SegmentFeed? {
        // MP4 chunk units never enter the urgent state; they are served chunk-wise, not relayed.
        guard unit.range == nil else { return nil }
        lock.lock()
        if stopped { lock.unlock(); return nil }
        // The player is waiting on this segment now (seek target / playhead boundary): bulk
        // prefetch must not compete for the same slow CDN. Cancelling the pump tasks is not
        // enough on its own — their late `finish` used to call `pump()` and restart bulk work
        // within milliseconds — so urgent also enters the exclusive state `pump()` honours until
        // the relay's first byte (or the anti-starvation expiry). An index miss (rendition /
        // not-yet-indexed segment) cancels all pump too: the player is still waiting on it.
        // Prefetch's own follow calls are not urgent and must not cancel each other.
        if urgent {
            beginUrgentLocked(key: unit.key)
            let target = index[unit.key]
            for i in Array(inFlight.keys) where i != target {
                inFlight[i]?.task.cancel(); inFlight[i] = nil
                if units.indices.contains(i), units[i].key != unit.key { feeds[units[i].key]?.cancelIfUnread() }
            }
            stvDiag("urgent follow \(stvDiagTarget(unit.url)) index=\(target.map(String.init) ?? "miss") pumpInFlight=\(inFlight.count)")
        } else if let until = urgentUntil, until > Date(), urgentKey != unit.key {
            // A pump task started before the exclusive state must not open a competing download
            // now. Returning nil makes the pump task abort instead of falling back to `fetch`.
            lock.unlock()
            return nil
        }
        guard let open else { lock.unlock(); return nil }
        if let f = feeds[unit.key], !f.hasFailed, !f.isAbandoned {
            if urgent { f.boostPriority() }
            lock.unlock()
            stvDiag("follow join \(stvDiagTarget(unit.url)) urgent=\(urgent)")
            return f
        }
        let feed = (urgent ? (openUrgent ?? open) : open)(unit, headers)
        feeds[unit.key] = feed
        let i = index[unit.key]
        lock.unlock()
        stvDiag("follow new \(stvDiagTarget(unit.url)) urgent=\(urgent)")
        Task { [weak self, store, token] in
            let d = try? await feed.data()
            guard let self else { return }
            // Length integrity is enforced by the feed; here the body itself is checked before
            // it may enter the cache (empty / HTML-JSON-text error page served as HTTP 200).
            let cacheable = d.map { stvIsCacheableSegment($0, mime: feed.mime) } ?? false
            if let d, cacheable { store.put(token, unit.key, d) }
            self.lock.withLock {
                if self.feeds[unit.key] === feed { self.feeds[unit.key] = nil }
                if let d, cacheable, let i { self.sizes[i] = d.count }
                if d != nil, !cacheable, let i { self.failures[i, default: 0] += 1 }
            }
            if d != nil, !cacheable {
                stvDiag("segment not cached (mime=\(feed.mime ?? "-") bytes=\(d?.count ?? 0)) \(stvDiagTarget(unit.url))")
            }
            if d != nil { self.pump() }
        }
        return feed
    }

    func status() -> (bytes: Int, until: Double, total: Int) {
        lock.lock(); defer { lock.unlock() }
        let s = PrefetchPlanner.status(units, start: start, sizes: sizes)
        return (s.bytes, s.until, sizes.values.reduce(0, +))
    }

    /// Cached bytes for a unit key (proxy serving path); records size if it was fetched elsewhere.
    func cached(_ key: String) -> Data? {
        guard let d = store.get(token, key) else { return nil }
        lock.lock(); if let i = index[key] { sizes[i] = d.count }; cacheHits += 1; lock.unlock()
        return d
    }

    /// Serve a unit: cache → in-flight download → fresh download (stored either way).
    func data(for key: String, fallback: PrefetchUnit) async throws -> Data {
        if let d = cached(key) { return d }
        lock.lock()
        let i = index[key]
        let running = i.flatMap { inFlight[$0]?.task }
        lock.unlock()
        if let running, let d = try? await running.value { return d }
        let d = try await fetch(fallback, headers)
        guard !d.isEmpty else { throw URLError(.badServerResponse) }
        store.put(token, key, d)
        lock.lock(); if let i { sizes[i] = d.count }; lock.unlock()
        pump()
        return d
    }

    private func pump() {
        lock.lock()
        guard !stopped, !paused, budget > 0, !units.isEmpty else { lock.unlock(); return }
        // Urgent-exclusive: a seek target is waiting on the CDN; start no bulk prefetch until
        // its first byte lands or the expiry fires (the timer re-pumps then).
        if let until = urgentUntil {
            if until > Date() { lock.unlock(); return }
            clearUrgentLocked()
        }
        if PrefetchStore.recentFreeSpace() < BufferSettings.lowStorage {
            lowStorage = true; lock.unlock()
            store.trimLater(to: 0); return
        }
        let known = sizes.values
        let estimate = known.isEmpty ? 1_500_000 : known.reduce(0, +) / known.count
        let picks = PrefetchPlanner.next(start: start, count: units.count, sizes: sizes, inFlight: Set(inFlight.keys),
                                         budget: budget, concurrency: BufferSettings.concurrency, estimate: estimate,
                                         skip: Set(failures.filter { $0.value >= 2 }.keys))
        for i in picks {
            let u = units[i]
            let token = self.token, store = self.store, fetch = self.fetch, headers = self.headers
            let followable = open != nil && u.range == nil
            let id = UUID()
            let task = Task<Data, Error> { [weak self] in
                var ok = false
                var cancelled = false
                defer { self?.finish(i, id: id, ok: ok, cancelled: cancelled) }
                do {
                    if let d = store.get(token, u.key) { self?.record(i, d.count); ok = true; return d }
                    let d: Data
                    if followable {
                        // A nil feed here means urgent-exclusive (or stopped): abort rather than
                        // opening a competing bulk download through `fetch`.
                        guard let feed = self?.follow(u) else { throw CancellationError() }
                        d = try await feed.data()      // `follow` stores it
                        try Task.checkCancellation()
                    } else {
                        d = try await fetch(u, headers)
                        try Task.checkCancellation()
                        guard !d.isEmpty else { throw URLError(.badServerResponse) }
                        store.put(token, u.key, d)
                    }
                    self?.record(i, d.count)
                    ok = true
                    return d
                } catch {
                    cancelled = Task.isCancelled || error is CancellationError
                        || (error as? URLError)?.code == .cancelled
                    throw error
                }
            }
            inFlight[i] = (id: id, task: task)
        }
        lock.unlock()
    }

    private func record(_ i: Int, _ n: Int) { lock.lock(); sizes[i] = n; lock.unlock() }

    /// Identity-checked completion: only the task currently recorded at `i` may clear the
    /// record, count a failure, or restart the pump. A cancelled task finishing late (after a
    /// seek cancelled and restarted work at the same index) is a no-op — previously it erased
    /// the new task's record, mis-counted failures, and pumped extra downloads past the
    /// concurrency limit.
    private func finish(_ i: Int, id: UUID, ok: Bool, cancelled: Bool) {
        lock.lock()
        guard inFlight[i]?.id == id else { lock.unlock(); return }
        inFlight[i] = nil
        if !ok && !cancelled { failures[i, default: 0] += 1 }
        lock.unlock()
        store.trimIfDue(to: BufferSettings.cacheCap)
        pump()
    }
}
