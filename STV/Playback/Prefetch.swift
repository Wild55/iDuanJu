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

/// When the urgent-exclusive gate may be released by its watchdog (1.0.42). While a player
/// relay for the target segment is still active the gate is held — head retries (5 s + 8 s)
/// used to outlast the old 9 s no-progress window, bulk prefetch came back mid-retry and
/// stole the bandwidth the retry needed. Release requires no active relay *and* no progress
/// for the whole window, or the 120 s hard cap (pathological trickle starving prefetch).
enum UrgentGatePolicy {
    static let hardCapSeconds: TimeInterval = 120
    /// 1.0.45: a committed seek whose player request has not arrived yet
    /// (`hasCommitPending`) and a Range tail-resume still pulling the target
    /// (`hasTailActive`) hold the gate exactly like an active relay — releasing
    /// to bulk in either gap re-split the CDN mid-recovery.
    static func shouldRelease(elapsedSinceBegin: TimeInterval, elapsedSinceProgress: TimeInterval,
                              noProgressWindow: TimeInterval, hasActiveRelay: Bool,
                              hasCommitPending: Bool = false, hasTailActive: Bool = false) -> Bool {
        if elapsedSinceBegin >= hardCapSeconds { return true }
        return !hasActiveRelay && !hasCommitPending && !hasTailActive
            && elapsedSinceProgress >= noProgressWindow
    }
}

/// Trickle detection for a segment download (1.0.42): bytes keep arriving, so neither the
/// stall watchdog nor the session idle timeout ever fires, yet throughput below the segment
/// bitrate means the player can never catch up. Such a download is cancelled and retried on
/// a fresh connection (bounded retries in the relay); a head that never arrives fails at the
/// total deadline instead of waiting forever.
enum RelayPacing {
    /// Total budget for a relay head across both attempts, counted from the
    /// first feed's creation (1.0.45: one retry only, first window widened —
    /// the old 5 s + 8 s + remainder ladder cancelled heads that were merely
    /// slow, and each cancel restarted the queue on the same CDN).
    static let headDeadlineSeconds: TimeInterval = 14
    static let headFirstWindowSeconds: TimeInterval = 6
    static let maxHeadAttempts = 2
    /// Head hedge (1.0.52b): a head still missing after this long gets a
    /// second parallel connection; first head wins, the original is NOT
    /// cancelled up front (cancelling restarted the CDN queue and the
    /// 9 s + retry ladder was most of the seek wait).
    static let headHedgeDelaySeconds: TimeInterval = 2.5
    /// Tail-resume head window (1.0.52b): was the 9 s first window on each
    /// of up to 4 attempts; a tail head that has not landed in 3 s is
    /// hedged / retried instead of serially waited out.
    static let tailHeadWindowSeconds: TimeInterval = 3
    /// Trickle cancel only below this fraction of the required rate
    /// (1.0.52b): cancelling at merely <1.0x bitrate restarted downloads
    /// that were nearly keeping up, discarded their bytes and churned
    /// connections during otherwise-normal playback.
    static let trickleCancelRateFraction: Double = 0.5
    /// Body stall: no byte for this long means a dead socket (was 4 s; slow
    /// CDNs pause longer than that between bursts and were Range-resumed
    /// into a restart loop).
    static let bodyStallSeconds: TimeInterval = 8
    /// Trickle is judged on the *recent* rate over this window (1.0.45), not
    /// the cumulative average since first byte: an early slow start (chain
    /// downloads splitting the CDN, TLS ramp) used to poison the average for
    /// the whole segment, so a download that had already recovered to full
    /// speed was still cancelled and restarted.
    static let trickleRecentWindowSeconds: TimeInterval = 4
    static let trickleMinWindowSeconds: TimeInterval = 3
    static let maxTrickleRetries = 2
    /// Conservative floor when neither playlist BANDWIDTH nor segment size/duration is known.
    static let fallbackBytesPerSecond: Double = 500_000

    /// Bytes/s the download must sustain: playlist BANDWIDTH if known, else the segment's
    /// own size over its duration, else the conservative fallback (only for segments big
    /// enough that the fallback is meaningful — a small audio segment is exempt).
    static func requiredBytesPerSecond(bandwidthBitsPerSecond: Double? = nil,
                                       segmentBytes: Int64, segmentDuration: Double) -> Double? {
        if let bw = bandwidthBitsPerSecond, bw > 0 { return bw / 8 }
        if segmentBytes > 0, segmentDuration > 0 { return Double(segmentBytes) / segmentDuration }
        if segmentBytes >= 1_000_000 { return fallbackBytesPerSecond }
        return nil
    }

    /// Recent-rate trickle verdict. Zero recent bytes is a stall, not a
    /// trickle — the body-stall watchdog owns that path, and any byte
    /// progress renews the stall/gate watchdogs instead of cancelling.
    static func isTrickleRecent(received: Int, expected: Int64,
                                recentBytes: Int, recentElapsed: TimeInterval,
                                requiredBytesPerSecond: Double?) -> Bool {
        guard let required = requiredBytesPerSecond, required > 0,
              recentElapsed >= trickleMinWindowSeconds, recentBytes > 0 else { return false }
        // Nearly done: restarting would waste more than finishing slowly.
        if expected > 0, Double(received) >= Double(expected) * 0.9 { return false }
        return Double(recentBytes) / recentElapsed < required * trickleCancelRateFraction
    }

    /// Rolling (time, received) samples for the recent-rate verdict.
    struct RecentRateTracker {
        private var samples: [(at: Date, received: Int)] = []
        /// Record a sample; returns the (bytes, elapsed) increment over the
        /// recent window once at least `trickleMinWindowSeconds` of history
        /// exists, else nil. Samples are thinned so per-chunk callers do not
        /// accumulate thousands of entries.
        mutating func record(received: Int, now: Date = Date()) -> (bytes: Int, elapsed: TimeInterval)? {
            if let last = samples.last {
                if received < last.received { samples = [] }        // restarted feed: fresh history
                else if now.timeIntervalSince(last.at) < 0.2, received == last.received { return window(now: now, received: received) }
            }
            samples.append((now, received))
            samples.removeAll { now.timeIntervalSince($0.at) > trickleRecentWindowSeconds + 1 }
            return window(now: now, received: received)
        }
        private func window(now: Date, received: Int) -> (bytes: Int, elapsed: TimeInterval)? {
            guard let first = samples.first else { return nil }
            let elapsed = now.timeIntervalSince(first.at)
            guard elapsed >= trickleMinWindowSeconds else { return nil }
            return (max(0, received - first.received), elapsed)
        }
    }
}

/// Chain deferral (1.0.43, tightened 1.0.45): after a seek, s+1 used to start
/// on the target segment's first byte (later: half in) and s+2 with it, so
/// downloads split one slow CDN and the first frame starved.
enum SeekChainPolicy {
    /// 1.0.52b: s+1 starts when the seek target has rendered, is complete,
    /// or is at least half in *with rate headroom* (>=1.25x bitrate, judged
    /// by the caller). Waiting for 100% (1.0.45) meant s+1 only started as
    /// playback reached it — the coordinator reports the first frame only
    /// once per episode and a seek never re-armed it, so every seek and
    /// every segment boundary re-buffered. Half-in without headroom still
    /// waits: splitting a CDN that is barely keeping up starves the frame.
    static func shouldStartNext(completed: Bool, firstFrameSeen: Bool,
                                receivedFraction: Double = 0, rateHeadroom: Bool = false) -> Bool {
        completed || firstFrameSeen || (receivedFraction >= 0.5 && rateHeadroom)
    }
    /// s+2 once the target completes, or s+1 itself is half in with
    /// headroom (steady-state lead instead of one-segment-at-a-time).
    static func shouldStartSecond(completed: Bool, nextReceivedFraction: Double = 0,
                                  nextRateHeadroom: Bool = false) -> Bool {
        completed || (nextReceivedFraction >= 0.5 && nextRateHeadroom)
    }
    /// Rate headroom verdict: sustained rate at least 1.25x the segment
    /// bitrate over at least a second since first byte.
    static func hasRateHeadroom(received: Int, expected: Int64, duration: Double,
                                firstByteAge: TimeInterval?) -> Bool {
        guard let age = firstByteAge, age >= 1, received > 0,
              let required = RelayPacing.requiredBytesPerSecond(segmentBytes: expected,
                                                                segmentDuration: duration),
              required > 0 else { return false }
        return Double(received) / age >= required * 1.25
    }
}

/// Range-parallel remainder policy (1.0.52b). Parallel Range slices of a
/// segment remainder are enabled only for a host where a 206 answer has
/// actually been observed AND the baked-in token has been reused
/// successfully (a second request / a different segment on the same host
/// succeeded); a host that answers a slice with 403/429 or a 200 full body
/// is disabled for the route and the relay falls back to single-stream
/// tail-resume without losing the prefix or recording an auth failure.
enum RangeParallelPolicy {
    static let minRemainderBytes = 1 << 20
    static let minSliceBytes = 256 << 10
    static func shouldEnable(observed206: Bool, tokenReusable: Bool, disabled: Bool,
                             knownBytes: Int, prefixBytes: Int) -> Bool {
        observed206 && tokenReusable && !disabled
            && knownBytes > prefixBytes && knownBytes - prefixBytes >= minRemainderBytes
    }
    /// Contiguous slices covering [prefix, total), at most `parts` of them,
    /// none smaller than `minSliceBytes` (except a single-slice remainder).
    static func slices(total: Int, prefix: Int, parts: Int = 3) -> [ClosedRange<Int>] {
        guard total > prefix, prefix >= 0 else { return [] }
        let remainder = total - prefix
        let n = max(1, min(parts, remainder / minSliceBytes))
        var out: [ClosedRange<Int>] = []
        var start = prefix
        for i in 0..<n {
            let end = i == n - 1 ? total - 1 : start + remainder / n - 1
            out.append(start...end)
            start = end + 1
        }
        return out
    }
    /// Slice answers that disable parallel Range for the host (fallback,
    /// never an auth failure: the single-stream path may still work).
    static func disablesHost(statusCode: Int) -> Bool {
        statusCode == 403 || statusCode == 429 || statusCode == 200
    }
}

/// Shared trickle-cancel budget (1.0.43): the prefetcher watchdog and the player
/// relay used to each allow `maxTrickleRetries` cancels of the same segment, so a
/// slow segment could be cancelled/Range-resumed up to twice that often, each
/// restart re-splitting bandwidth with the chain. One budget per segment per
/// urgent episode now: total trickle cancels <= `maxCancels`, whoever asks.
enum TrickleCancelBudgetPolicy {
    static let maxCancels = RelayPacing.maxTrickleRetries
    static func canCancel(used: Int) -> Bool { used < maxCancels }
}

/// Upstream segment answers that mean the baked-in token/address is dead: retrying the same
/// URL can never succeed, only a fresh resolve (plugin play()) can.
enum SegmentAuthFailure {
    static func isAuthCode(_ code: Int) -> Bool { code == 401 || code == 403 || code == 404 }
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
    /// Pump concurrency (1.0.52b): 3 ahead-segments at graded priority.
    /// With the gate no longer held through steady playback this builds a
    /// multi-segment lead; per-connection CDN throttling made 2 too slow
    /// to outrun the bitrate once chain/relay split the same host.
    static let concurrency = 3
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
        var seenKeys: Set<String> = []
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
                let pathID = "\(u.host ?? "")\(u.path)"
                if let br = byteRange, case let off = br.off ?? lastEnd[pathID] ?? 0, off >= 0, br.len <= Int.max - off {
                    range = off...(off + br.len - 1); lastEnd[pathID] = off + br.len
                }
                // Identity is host+path (query token dropped). A playlist that reuses one path
                // for several segments (distinguished only by query) gets an index suffix so
                // units stay distinct; the proxy resolves those by exact URL (see resolveUnit).
                var segKey = PrefetchStore.segmentKey(u, range: range)
                if seenKeys.contains(segKey) { segKey += "#\(out.count)" }
                seenKeys.insert(segKey)
                out.append(PrefetchUnit(key: segKey, url: u, range: range, start: t, duration: d))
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
        // Contiguous lead only (1.0.52b): bytes cached beyond a hole do not
        // keep playback alive, and counting them toward the budget stopped
        // the pump from ever filling the hole at the playhead.
        var ahead = 0
        var j = start
        while let n = sizes[j] { ahead += n; j += 1 }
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

    /// Cache/dedup key for a segment URL: scheme+host+path (+ byte range), query dropped.
    /// CDN tokens live in the query and rotate between playlist fetches; keying on the full
    /// URL made every re-resolved playlist miss the cache and the in-flight feed, and made
    /// `setUnits` treat a token rotation as a brand-new unit list. The token stays on the
    /// request URL itself — it is just not part of the identity.
    static func segmentKey(_ url: URL, range: ClosedRange<Int>? = nil) -> String {
        var base = "\(url.scheme ?? "")://\(url.host ?? "")\(url.path)"
        if let range { base += "#\(range.lowerBound)-\(range.upperBound)" }
        return key(base)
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

    /// Move cached segments from a released route token to its replacement
    /// (1.0.48). Segment keys drop the query, so segments buffered before a
    /// long-background reopen hit under the fresh token instead of being
    /// deleted and re-downloaded cold.
    func adopt(from old: String, to new: String) {
        guard old != new else { return }
        lock.lock(); defer { lock.unlock() }
        let src = root.appendingPathComponent(old)
        let dst = root.appendingPathComponent(new)
        guard let names = try? fm.contentsOfDirectory(atPath: src.path) else { return }
        try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
        for name in names {
            let target = dst.appendingPathComponent(name)
            if !fm.fileExists(atPath: target.path) {
                try? fm.moveItem(at: src.appendingPathComponent(name), to: target)
            }
        }
        try? fm.removeItem(at: src)
    }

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
    private var headers: [String: String]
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
    /// Urgent-exclusive state (seek target): while set, no `Prefetcher` starts bulk prefetch
    /// (global gate below — the next-episode prefetcher used to bypass the per-instance state
    /// and compete with the seek target, 7–8 concurrent downloads on one CDN). Released when
    /// the target segment's relay completes or the playhead moves past it; the watchdog only
    /// releases on *no progress* (`urgentExclusiveSeconds` without a byte), not on a fixed
    /// 9 s clock — first-byte release let bulk work back in while the segment was still
    /// trickling and the player still waiting.
    private var urgentKey: String?
    private var urgentUntil: Date?
    private var urgentGeneration = 0
    private var urgentTimer: Task<Void, Never>?
    private var urgentBeganAt: Date?
    private var urgentLastProgressAt: Date?
    private var urgentLastReceived = 0
    /// First byte of the target segment is in: the next two segments may prefetch in
    /// parallel (chain) without releasing the gate to bulk work (1.0.42).
    private var urgentFirstByteSeen = false
    /// First frame of the urgent target is on screen (coordinator reports it):
    /// only then may the s+1 chain start before the target completes (1.0.45).
    private var urgentFirstFrameSeen = false
    /// Range tail-resume feeds by segment key (1.0.45): registered by the relay
    /// so their bytes count as progress, the urgent gate stays held, and the
    /// pump does not start a duplicate whole-segment download beside them.
    private var tailFeeds: [String: SegmentFeed] = [:]
    /// Contiguous prefix of a segment whose relay dropped mid-body, retained
    /// so the next relay Range-resumes from here instead of re-downloading
    /// bytes already received (1.0.45). Bounded: newest few segments only.
    private var partials: [String: (data: Data, expected: Int)] = [:]
    private var partialOrder: [String] = []
    private var urgentChainKeys: Set<String> = []
    /// 0 = no chain yet, 1 = s+1 started, 2 = s+2 started (`SeekChainPolicy`).
    private var urgentChainStage = 0
    /// Shared trickle-cancel budget per segment key (prefetcher watchdog + relay).
    private var urgentTrickleRetries: [String: Int] = [:]
    /// Speculative scrub warm-up target (1.0.43): low-priority follow started while
    /// the user is still dragging, boosted to urgent on release, cancelled when the
    /// drag target moves or the scrub is abandoned.
    private var speculativeKey: String?
    /// Scrub warm-up also pulls s+1 (1.0.52b) so release does not land on
    /// a single segment with nothing behind it.
    private var speculativeNextKey: String?
    /// Seek/speculation asked for before the media playlist units were known;
    /// honoured as soon as `setUnits` lands instead of waiting for the player.
    private var pendingSeekPosition: Double?
    private var pendingSpeculativePosition: Double?
    /// Set when urgent begins under `lock`; the cross-instance gate effects run after unlock.
    private var gateNotifyPending = false
    private let urgentExclusiveSeconds: TimeInterval

    // MARK: Global urgent gate (all prefetchers, incl. next-episode preload)
    private final class WeakBox { weak var value: Prefetcher?; init(_ v: Prefetcher) { value = v } }
    private static let gateLock = NSLock()
    nonisolated(unsafe) private static var gateOwners: [ObjectIdentifier: Date] = [:]
    nonisolated(unsafe) private static var registry: [ObjectIdentifier: WeakBox] = [:]

    /// True while any prefetcher holds the urgent gate (seek target in flight).
    static var urgentGateActive: Bool {
        gateLock.withLock {
            let now = Date()
            gateOwners = gateOwners.filter { $0.value > now }
            return !gateOwners.isEmpty
        }
    }

    private static func gateActive(excluding me: ObjectIdentifier) -> Bool {
        gateLock.withLock {
            let now = Date()
            gateOwners = gateOwners.filter { $0.value > now }
            return gateOwners.keys.contains { $0 != me }
        }
    }

    private func gateRegister(until: Date) {
        Self.gateLock.withLock { Self.gateOwners[ObjectIdentifier(self)] = until }
    }

    private func gateUnregister() {
        Self.gateLock.withLock { Self.gateOwners[ObjectIdentifier(self)] = nil }
    }

    /// Gate just began: cancel other prefetchers' bulk downloads (next-episode preload pump
    /// included) so the seek target gets the CDN to itself. Player relays are untouched.
    private func flushGateNotify() {
        let pending: Bool = lock.withLock { defer { gateNotifyPending = false }; return gateNotifyPending }
        guard pending else { return }
        let others: [Prefetcher] = Self.gateLock.withLock {
            Self.registry = Self.registry.filter { $0.value.value != nil }
            return Self.registry.values.compactMap { $0.value }.filter { $0 !== self }
        }
        for other in others { other.cancelBulkForGate() }
    }

    /// Gate released: every prefetcher may pump again.
    private static func pumpAll() {
        let all: [Prefetcher] = gateLock.withLock {
            registry = registry.filter { $0.value.value != nil }
            return registry.values.compactMap { $0.value }
        }
        for pf in all { pf.pump() }
    }

    /// Another prefetcher's seek target owns the CDN: drop bulk work, keep player relays.
    private func cancelBulkForGate() {
        lock.lock()
        let had = !inFlight.isEmpty
        cancelBulkLocked(exceptKey: nil)
        // Chain downloads are not pump tasks; cancel those too (player relays keep
        // reading: cancelIfUnread only drops feeds nobody is reading).
        for (key, feed) in feeds where key != urgentKey { feed.cancelIfUnread() }
        if speculativeKey != urgentKey { speculativeKey = nil; speculativeNextKey = nil }
        lock.unlock()
        if had { stvDiag("urgent gate: bulk prefetch cancelled token=\(token.prefix(4))") }
    }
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
        Self.gateLock.withLock { Self.registry[ObjectIdentifier(self)] = WeakBox(self) }
    }

    deinit {
        gateUnregister()
        Self.gateLock.withLock { Self.registry[ObjectIdentifier(self)] = nil }
    }

    var inFlightCount: Int { lock.withLock { inFlight.count } }
    var startSnapshot: Int { lock.withLock { start } }
    var urgentActive: Bool { lock.withLock { urgentUntil.map { $0 > Date() } ?? false } }
    var urgentTargetKey: String? { lock.withLock { urgentKey } }
    var urgentChainKeySet: Set<String> { lock.withLock { urgentChainKeys } }
    var urgentChainStageSnapshot: Int { lock.withLock { urgentChainStage } }
    var speculativeTargetKey: String? { lock.withLock { speculativeKey } }
    func trickleCancelCount(for key: String) -> Int { lock.withLock { urgentTrickleRetries[key] ?? 0 } }
    /// Bytes downloaded so far (cached + in-flight feeds): the coordinator watchdog renews
    /// instead of failing over while this keeps growing.
    var downloadProgressBytes: Int { progressSample().bytes }

    /// Watchdog progress across *every* download path (1.0.45): cached sizes,
    /// follow feeds, Range tail-resumes and retained partials. Tail bytes used
    /// to be invisible, so a seek/mid-playback stall watchdog saw "no progress"
    /// for 15 s while the tail was actively delivering, then refreshed the
    /// address and deleted the cache. `lastByteAge` is the freshest byte on
    /// any path; `targetReceived` is bytes in hand for the urgent target
    /// (nil when there is no urgent target) for the zero-byte refresh test.
    func progressSample() -> (bytes: Int, lastByteAge: TimeInterval?, targetReceived: Int?) {
        lock.withLock {
            var total = sizes.values.reduce(0, +)
            var freshest: TimeInterval?
            for (key, feed) in feeds where index[key].flatMap({ sizes[$0] }) == nil {
                total += feed.progress.received
            }
            for feed in tailFeeds.values { total += feed.progress.received }
            for (key, partial) in partials where index[key].flatMap({ sizes[$0] }) == nil && feeds[key] == nil {
                total += partial.data.count
            }
            for feed in feeds.values {
                if let age = feed.lastByteAge { freshest = min(freshest ?? age, age) }
            }
            for feed in tailFeeds.values {
                if let age = feed.lastByteAge { freshest = min(freshest ?? age, age) }
            }
            var target: Int?
            if let key = urgentKey {
                if let i = index[key], let n = sizes[i] { target = n }
                else {
                    target = max(feeds[key]?.progress.received ?? 0,
                                 partials[key]?.data.count ?? 0)
                    if let tail = tailFeeds[key] {
                        target = max(target ?? 0, (partials[key]?.data.count ?? 0) + tail.progress.received)
                    }
                }
            }
            return (total, freshest, target)
        }
    }

    /// Relay registers its Range tail-resume feed (nil unregisters).
    func registerTailFeed(key: String, feed: SegmentFeed?) {
        lock.withLock {
            if let feed { tailFeeds[key] = feed } else { tailFeeds[key] = nil }
        }
    }
    var hasTailActive: Bool { lock.withLock { !tailFeeds.isEmpty } }
    func hasPartialOrTail(key: String) -> Bool {
        lock.withLock { partials[key] != nil || tailFeeds[key] != nil }
    }

    func partialSegment(key: String) -> (data: Data, expected: Int)? {
        lock.withLock { partials[key] }
    }

    /// Retain a dropped relay's contiguous prefix for Range resume.
    func storePartial(key: String, data: Data, expected: Int) {
        guard !data.isEmpty, expected > data.count else { return }
        lock.withLock {
            if partials[key] == nil { partialOrder.append(key) }
            partials[key] = (data, expected)
            while partialOrder.count > 4 {
                partials[partialOrder.removeFirst()] = nil
            }
        }
    }

    /// A relay assembled the whole segment (main feed + tail): cache it and
    /// record its size, so the next request is a cache hit instead of a
    /// re-download of bytes already delivered once.
    func storeCompletedSegment(key: String, data: Data, mime: String?) {
        guard stvIsCacheableSegment(data, mime: mime) else { return }
        store.put(token, key, data)
        lock.withLock {
            partials[key] = nil
            partialOrder.removeAll { $0 == key }
            if let i = index[key] { sizes[i] = data.count }
        }
    }

    /// `lock` is held. Cancel every bulk pump task — including ones inside the old
    /// `[s, s+2)` window, which used to keep competing with the seek target. The target
    /// segment's own feed survives only if bytes are already flowing or a relay is reading
    /// it (joining beats restarting); a byte-less bulk feed is dropped so the urgent
    /// request opens a fresh high-priority connection instead of inheriting a stuck socket.
    private func cancelBulkLocked(exceptKey: String?) {
        cancelBulkLocked(exceptKeys: exceptKey.map { Set([$0]) } ?? Set<String>())
    }
    private func cancelBulkLocked(exceptKeys: Set<String>) {
        for i in Array(inFlight.keys) {
            guard units.indices.contains(i) else {
                inFlight[i]?.task.cancel(); inFlight[i] = nil; continue
            }
            let key = units[i].key
            if exceptKeys.contains(key) { continue }
            inFlight[i]?.task.cancel(); inFlight[i] = nil
            feeds[key]?.cancelIfUnread()
        }
    }
    func failureCount(_ i: Int) -> Int { lock.withLock { failures[i] ?? 0 } }

    func updateHeaders(_ new: [String: String]) {
        lock.lock(); headers = new; lock.unlock()
    }

    func setUnits(_ new: [PrefetchUnit]) {
        lock.lock()
        // Keys are de-tokenised (host+path), so a re-resolved playlist whose segment tokens
        // merely rotated compares equal here and nothing is torn down. A genuinely new list
        // (variant switch) keeps sizes/failures for keys that survive, and — unlike before —
        // does NOT clear the urgent state: I-frame/audio/subtitle rendition playlists and
        // variant re-fetches used to wipe the seek target's exclusivity mid-seek.
        if new.map(\.key) != units.map(\.key) {
            inFlight.values.forEach { $0.task.cancel() }; inFlight = [:]
            let oldUnits = units, oldSizes = sizes, oldFailures = failures
            units = new
            index = Dictionary(new.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { a, _ in a })
            sizes = [:]; failures = [:]
            for (oldIndex, unit) in oldUnits.enumerated() {
                guard let ni = index[unit.key] else { continue }
                if let n = oldSizes[oldIndex] { sizes[ni] = n }
                if let f = oldFailures[oldIndex] { failures[ni] = f }
            }
            if let sk = speculativeKey, index[sk] == nil { speculativeKey = nil; speculativeNextKey = nil }
            for key in Array(feeds.keys) where index[key] == nil && key != urgentKey {
                // Keep feeds a relay is still reading: dropping the record loses de-duplication
                // and the retry path would open a second download of the same segment.
                if feeds[key]?.hasReaders == true { continue }
                feeds[key]?.cancelIfUnread()
                feeds[key] = nil
            }
            if new.allSatisfy({ $0.range == nil }) {
                start = PrefetchPlanner.startIndex(new, time: position)
            } else if start >= new.count {
                start = 0   // MP4 chunk units: `position` is seconds, not a chunk index
            }
        } else {
            units = new   // same identity, fresher tokenised URLs for future requests
        }
        // A seek/speculation that arrived before the playlist: start its download
        // now, ahead of the player's own request (1.0.43 commit-immediately).
        var pendingSeekUnit: PrefetchUnit?
        var pendingSpecPos: Double?
        if !units.isEmpty, units.allSatisfy({ $0.range == nil }) {
            if pendingSeekPosition != nil {
                pendingSeekUnit = units[PrefetchPlanner.startIndex(units, time: position)]
                pendingSeekPosition = nil
                pendingSpeculativePosition = nil
            } else if let pos = pendingSpeculativePosition {
                pendingSpecPos = pos
                pendingSpeculativePosition = nil
            }
        }
        lock.unlock()
        if let pendingSeekUnit {
            _ = follow(pendingSeekUnit, urgent: true)
        } else if let pendingSpecPos {
            _ = speculatePosition(pendingSpecPos)
        }
        pump()
    }

    /// The unit a player segment request refers to: exact URL match first (playlists that
    /// reuse one path with per-segment query), then de-tokenised key, else a synthetic unit.
    func resolveUnit(upstream: URL) -> PrefetchUnit {
        lock.lock(); defer { lock.unlock() }
        if let i = units.firstIndex(where: { $0.url == upstream }) { return units[i] }
        let key = PrefetchStore.segmentKey(upstream)
        if let i = index[key] {
            // Fresh tokenised URL from the unit list (1.0.66): the
            // request's upstream may carry the dead token after an
            // in-place route refresh.
            return units[i]
        }
        // 1.0.71: CDN host can rotate on re-resolve; match by filename.
        if let i = units.firstIndex(where: { $0.url.lastPathComponent == upstream.lastPathComponent }) {
            return units[i]
        }
        return PrefetchUnit(key: key, url: upstream, range: nil, start: 0, duration: 0)
    }

    func setPosition(_ seconds: Double, seek: Bool = false) {
        lock.lock()
        position = seconds
        let s = PrefetchPlanner.startIndex(units, time: seconds)
        let old = start
        let changed = s != start
        start = s
        // Commit-immediately (1.0.43): a seek starts the target segment's urgent
        // download right here instead of waiting for the player to ask the proxy
        // for it (that serial wait was seconds on a slow CDN). `follow` de-dupes:
        // a speculative/bulk feed already running is joined and boosted.
        var targetUnit: PrefetchUnit?
        if seek {
            pendingSpeculativePosition = nil
            if units.isEmpty {
                pendingSeekPosition = seconds
            } else if units.allSatisfy({ $0.range == nil }), units.indices.contains(s) {
                targetUnit = units[s]
            }
        }
        if changed { // seek: drop downloads outside the new playhead window (both backward and forward jumps)
            let jump = s < old || s > old + 1
            if jump {
                // Seek target is absolute priority (1.0.42): cancel *all* bulk, including
                // the s+1 download inside the old window — it competed with the target
                // for the same CDN while the player waited on its first byte.
                cancelBulkLocked(exceptKey: units.indices.contains(s) ? units[s].key : nil)
            } else {
                // Window widened past the pump concurrency (1.0.52b): the
                // playhead advancing one segment used to cancel the s+2
                // download the pump had just started (connection churn).
                for i in Array(inFlight.keys) where i < s || i >= s + BufferSettings.concurrency + 2 {
                    inFlight[i]?.task.cancel(); inFlight[i] = nil
                    if units.indices.contains(i) { feeds[units[i].key]?.cancelIfUnread() }
                }
            }
            // A jump (not the playhead crossing into the next segment) is a seek: give the target
            // segment the CDN to itself until its first byte lands, and stop relays still pulling
            // segments outside the target window — they would otherwise download whole old
            // segments in the background. Index-miss feeds (renditions, unknown keys) are kept.
            // MP4 chunk streams do not enter the exclusive state.
            if jump, units.allSatisfy({ $0.range == nil }) {
                // Name the target unit: a stale relay ending must not release this seek's
                // exclusivity, only the target segment completing (or a newer request) may.
                beginUrgentLocked(key: units.indices.contains(s) ? units[s].key : nil)
                cancelStaleRelaysLocked(around: s)
                stvDiag("seek pos=\(Int(seconds))s unit \(old)->\(s) exclusive pumpInFlight=\(inFlight.count)")
            }
        } else if seek, let targetUnit, urgentKey != targetUnit.key {
            // Same/next-segment seek: no jump, but the player is about to wait on
            // this segment — same absolute priority as a jump target.
            cancelBulkLocked(exceptKey: targetUnit.key)
            beginUrgentLocked(key: targetUnit.key)
            cancelStaleRelaysLocked(around: s)
        }
        if seek { cancelSpeculationLocked(except: targetUnit?.key) }
        // Playhead moved past the urgent segment: it is buffered and playing, release.
        var released = false
        if let key = urgentKey, let ui = index[key], s > ui {
            clearUrgentLocked()
            released = true
        }
        lock.unlock()
        flushGateNotify()
        if let targetUnit {
            if cached(targetUnit.key) != nil {
                endUrgentExclusive(for: targetUnit.key)
            } else {
                _ = follow(targetUnit, urgent: true)
            }
        }
        if released { Self.pumpAll() } else { pump() }
    }

    /// Scrub warm-up (1.0.43): while the user drags, start the would-be target
    /// segment at bulk priority so release joins a download already in flight
    /// instead of opening one cold. Moving the drag cancels the old speculation;
    /// committing boosts it via `setPosition(seek:)`/`follow(urgent:)`.
    @discardableResult
    func speculatePosition(_ seconds: Double) -> Bool {
        lock.lock()
        guard !stopped else { lock.unlock(); return false }
        guard !units.isEmpty else {
            pendingSpeculativePosition = seconds
            lock.unlock()
            return false
        }
        guard units.allSatisfy({ $0.range == nil }) else { lock.unlock(); return false }
        // No feed opener (strip sites): speculation cannot download, and
        // must not cancel bulk work for a warm-up that will not happen.
        guard open != nil else { lock.unlock(); return false }
        let idx = PrefetchPlanner.startIndex(units, time: seconds)
        let unit = units[idx]
        let nextUnit = units.indices.contains(idx + 1) ? units[idx + 1] : nil
        if speculativeKey == unit.key, let f = feeds[unit.key], !f.hasFailed, !f.isAbandoned {
            lock.unlock()
            return true
        }
        // Already the urgent target or a chain segment: nothing to warm up.
        if urgentKey == unit.key || urgentChainKeys.contains(unit.key) {
            lock.unlock()
            return true
        }
        cancelSpeculationLocked(except: unit.key)
        speculativeKey = unit.key
        speculativeNextKey = nextUnit?.key
        // Warm-up pauses bulk (1.0.52b): the pump used to keep pulling
        // ahead-segments at the old position while the scrub target waited
        // at bulk priority 0.1 behind them.
        cancelBulkLocked(exceptKeys: Set([unit.key, nextUnit?.key].compactMap { $0 }))
        lock.unlock()
        if cached(unit.key) != nil {
            lock.withLock { if speculativeKey == unit.key { speculativeKey = nil; speculativeNextKey = nil } }
            pump()
            return true
        }
        // Raised priority (0.75, below the player's 1.0); speculative feeds
        // are exempt from this prefetcher's own urgent gate (steady-state
        // handover held it almost permanently) but not another stream's.
        guard follow(unit, priority: 0.75, speculative: true) != nil else {
            lock.withLock {
                if speculativeKey == unit.key { speculativeKey = nil; speculativeNextKey = nil }
            }
            pump()
            return false
        }
        if let nextUnit, cached(nextUnit.key) == nil {
            _ = follow(nextUnit, priority: 0.5, speculative: true)
        }
        stvDiag("scrub speculate \(stvDiagTarget(unit.url)) +next=\(nextUnit != nil)")
        return true
    }

    /// Scrub abandoned (interrupted gesture / episode change): drop the warm-up.
    func cancelSpeculation() {
        lock.lock()
        pendingSpeculativePosition = nil
        cancelSpeculationLocked(except: nil)
        lock.unlock()
        pump()   // bulk was paused for the warm-up; resume it
    }

    /// `lock` is held. Cancel the speculative feed unless it is `except` (being
    /// boosted to urgent), already urgent/chain, or being read by a relay.
    private func cancelSpeculationLocked(except: String?) {
        let keys = [speculativeKey, speculativeNextKey].compactMap { $0 }
        speculativeKey = nil
        speculativeNextKey = nil
        for key in keys where key != except && key != urgentKey && !urgentChainKeys.contains(key) {
            feeds[key]?.cancelIfUnread()
        }
    }

    /// `lock` is held. Force-cancel feeds a relay is still reading outside `[s, s+2]`
    /// (the target plus its two chain segments); the s-1 relay the old window kept is a
    /// segment the playhead has already left and only steals bandwidth from the target.
    private func cancelStaleRelaysLocked(around s: Int) {
        for (key, feed) in Array(feeds) {
            guard let i = index[key], i < s || i > s + 2, feed.hasReaders else { continue }
            feed.forceCancelForSeek()
            feeds[key] = nil
            stvDiag("seek cancel stale relay unit=\(i) target=\(s)")
        }
    }

    /// `lock` is held. Enter/refresh the urgent-exclusive state. The gate is held until
    /// the target segment's relay completes, the player cancels it, or the playhead/buffer
    /// passes it — the watchdog only releases when there is *no active relay* and no
    /// progress for `urgentExclusiveSeconds`, with a 120 s hard cap (1.0.42: the old 9 s
    /// no-progress release fired mid head-retry, 5 s + 8 s, and bulk work stole the retry's
    /// bandwidth). A retry for the same key counts as progress and renews the window.
    private func beginUrgentLocked(key: String?) {
        let newTarget = urgentKey != key
        urgentKey = key
        let now = Date()
        // Gate expiry is only the anti-starvation backstop other prefetchers poll; while a
        // relay is active the timer keeps renewing it (see below).
        urgentUntil = now.addingTimeInterval(max(urgentExclusiveSeconds, 15))
        if newTarget || urgentBeganAt == nil {
            urgentBeganAt = now
            urgentLastReceived = 0
            urgentFirstByteSeen = false
            urgentFirstFrameSeen = false
            // Trickle-cancel budget is NOT reset here (1.0.45): it used to be
            // cleared across relays/gate episodes, so the same slow segment
            // could be cancelled far more than maxCancels times in total.
            // It lives for the prefetcher's lifetime (stop() clears it).
            urgentChainKeys = []
            urgentChainStage = 0
        }
        // Every begin — including a same-key head retry — is progress: the relay is still
        // actively trying to land this segment, so the no-progress clock restarts.
        urgentLastProgressAt = now
        // Re-notify the gate on every seek so other prefetchers drop bulk work again even
        // if they restarted chain/bulk downloads since the last notification.
        gateNotifyPending = true
        gateRegister(until: urgentUntil!)
        urgentGeneration += 1
        let generation = urgentGeneration
        urgentTimer?.cancel()
        let tick = min(0.25, max(0.02, urgentExclusiveSeconds / 9))
        urgentTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                // 0 = superseded, 1 = hold, 2 = release, 3 = first byte,
                // 4 = chain may be due (target progress crossed a threshold).
                let outcome: Int = self.lock.withLock {
                    guard self.urgentGeneration == generation, self.urgentUntil != nil else { return 0 }
                    let now = Date()
                    let feed = self.urgentKey.flatMap { self.feeds[$0] }
                    var firstByte = false
                    if let feed {
                        let received = feed.progress.received
                        if received > self.urgentLastReceived {
                            self.urgentLastReceived = received
                            self.urgentLastProgressAt = now
                            if !self.urgentFirstByteSeen { firstByte = true }
                        } else if (feed.lastByteAge ?? .infinity) < self.urgentExclusiveSeconds {
                            self.urgentLastProgressAt = now
                        }
                    }
                    // Active = feed still downloading, reader or not: a
                    // commit-immediately download the player has not asked
                    // for yet still owns the CDN (1.0.45).
                    let hasActiveRelay = feed.map { !$0.hasFailed && !$0.isAbandoned && !$0.isFinished } ?? false
                    let hasTailActive = self.urgentKey.map { self.tailFeeds[$0] != nil } ?? false
                    if UrgentGatePolicy.shouldRelease(
                        elapsedSinceBegin: now.timeIntervalSince(self.urgentBeganAt ?? now),
                        elapsedSinceProgress: now.timeIntervalSince(self.urgentLastProgressAt ?? now),
                        noProgressWindow: self.urgentExclusiveSeconds,
                        hasActiveRelay: hasActiveRelay,
                        hasCommitPending: self.pendingSeekPosition != nil,
                        hasTailActive: hasTailActive) {
                        self.urgentKey = nil; self.urgentUntil = nil; self.urgentTimer = nil
                        self.urgentBeganAt = nil; self.urgentLastProgressAt = nil
                        self.urgentFirstByteSeen = false; self.urgentFirstFrameSeen = false
                        self.urgentChainKeys = []
                        self.urgentChainStage = 0
                        return 2
                    }
                    self.urgentUntil = now.addingTimeInterval(max(self.urgentExclusiveSeconds, 15))
                    if firstByte { return 3 }
                    return (self.urgentFirstByteSeen && self.urgentChainStage < 2) ? 4 : 1
                }
                if outcome == 0 { return }
                if outcome == 2 {
                    self.gateUnregister()
                    stvDiag("urgent exclusive released by watchdog (no active relay / hard cap), pump resumes")
                    Self.pumpAll()
                    return
                }
                self.gateRegister(until: Date().addingTimeInterval(max(self.urgentExclusiveSeconds, 15)))
                if outcome == 3, let key = self.urgentTargetKey { self.noteUrgentFirstByte(for: key) }
                if outcome == 4, let key = self.urgentTargetKey { self.evaluateChain(for: key) }
            }
        }
    }

    /// `lock` is held.
    private func clearUrgentLocked() {
        urgentKey = nil
        urgentUntil = nil
        urgentBeganAt = nil
        urgentLastProgressAt = nil
        urgentLastReceived = 0
        urgentFirstByteSeen = false
        urgentFirstFrameSeen = false
        urgentChainKeys = []
        urgentChainStage = 0
        // urgentTrickleRetries deliberately kept across relays (1.0.45).
        urgentGeneration += 1
        urgentTimer?.cancel()
        urgentTimer = nil
        gateUnregister()
    }

    /// Target segment's first byte reached the player. Chain segments do not
    /// start here (1.0.45): s+1 waits for completion or the first frame, s+2
    /// for completion (`SeekChainPolicy`), so the first frame gets the CDN
    /// alone. Idempotent: later calls re-evaluate against current progress
    /// (a completed target starts both).
    func noteUrgentFirstByte(for key: String) {
        let ok: Bool = lock.withLock {
            guard urgentUntil != nil, urgentKey == key else { return false }
            urgentFirstByteSeen = true
            urgentLastProgressAt = Date()
            return true
        }
        if ok { evaluateChain(for: key) }
    }

    /// Coordinator: the urgent target's first frame is on screen — s+1 may
    /// start now even before the target segment completes (1.0.45).
    func noteUrgentFirstFrame() {
        let key: String? = lock.withLock {
            guard urgentUntil != nil, let k = urgentKey else { return nil }
            urgentFirstFrameSeen = true
            urgentLastProgressAt = Date()
            return k
        }
        if let key { evaluateChain(for: key) }
    }

    /// Start whichever chain segments the target's progress now allows.
    func evaluateChain(for key: String) {
        let toStart: [PrefetchUnit] = lock.withLock {
            guard urgentUntil != nil, urgentKey == key, let i = index[key] else { return [] }
            func progressOf(_ j: Int) -> (fraction: Double, headroom: Bool, done: Bool) {
                if sizes[j] != nil { return (1, true, true) }
                guard units.indices.contains(j), let feed = feeds[units[j].key] else { return (0, false, false) }
                let pr = feed.progress
                let fraction = pr.expected > 0 ? Double(pr.received) / Double(pr.expected) : 0
                let headroom = SeekChainPolicy.hasRateHeadroom(
                    received: pr.received, expected: pr.expected,
                    duration: units[j].duration, firstByteAge: feed.firstByteAge)
                return (fraction, headroom, pr.expected > 0 && Int64(pr.received) >= pr.expected)
            }
            let target = progressOf(i)
            let completed = target.done
            var out: [PrefetchUnit] = []
            // A chain segment with a retained partial / active tail-resume is
            // already being recovered by its relay: starting it here would
            // duplicate the download (1.0.45).
            func chainable(_ j: Int) -> Bool {
                units.indices.contains(j) && sizes[j] == nil && (failures[j] ?? 0) < 2
                    && partials[units[j].key] == nil && tailFeeds[units[j].key] == nil
            }
            if urgentChainStage < 1,
               SeekChainPolicy.shouldStartNext(completed: completed, firstFrameSeen: urgentFirstFrameSeen,
                                               receivedFraction: target.fraction,
                                               rateHeadroom: target.headroom) {
                urgentChainStage = 1
                if chainable(i + 1) {
                    urgentChainKeys.insert(units[i + 1].key)
                    out.append(units[i + 1])
                }
            }
            if urgentChainStage < 2 {
                let next = progressOf(i + 1)
                if SeekChainPolicy.shouldStartSecond(completed: completed,
                                                     nextReceivedFraction: next.fraction,
                                                     nextRateHeadroom: next.headroom) {
                    urgentChainStage = 2
                    if chainable(i + 2) {
                        urgentChainKeys.insert(units[i + 2].key)
                        out.append(units[i + 2])
                    }
                }
            }
            return out
        }
        for unit in toStart where cached(unit.key) == nil {
            stvDiag("urgent chain prefetch \(stvDiagTarget(unit.url))")
            // Chain priority 0.75 (1.0.52b): at bulk 0.1 the chain lost to
            // every player relay and arrived after the playhead did.
            _ = follow(unit, priority: 0.75)   // chain keys are exempt from the urgent block in `follow`
        }
    }

    /// Claim one trickle cancel from the shared per-segment budget (1.0.43).
    /// Both the prefetcher watchdog and the player relay ask here, so the same
    /// segment is cancelled at most `TrickleCancelBudgetPolicy.maxCancels`
    /// times per urgent episode in total. Cancelling the urgent target first
    /// pauses the chain (its feeds are dropped unread) so the retry/Range
    /// resume is observed without chain downloads splitting the bandwidth;
    /// the chain re-arms only when the new attempt passes the old progress.
    func claimTrickleCancel(for key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let used = urgentTrickleRetries[key] ?? 0
        guard TrickleCancelBudgetPolicy.canCancel(used: used) else { return false }
        urgentTrickleRetries[key] = used + 1
        if key == urgentKey { pauseChainLocked() }
        return true
    }

    /// `lock` is held.
    private func pauseChainLocked() {
        for key in urgentChainKeys { feeds[key]?.cancelIfUnread() }
        urgentChainKeys = []
        urgentChainStage = 0
        urgentFirstByteSeen = false
        urgentFirstFrameSeen = false
    }

    /// The player is waiting on this segment now. Also used for player requests that bypass
    /// `follow` (Range slices) so bulk prefetch still yields. Cancels all bulk pump work
    /// (this instance and, via the gate, every other prefetcher); an index miss cancels all.
    func noteUrgentPlayerRequest(key: String) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        beginUrgentLocked(key: key)
        let target = index[key]
        // Joining an already-flowing chain/pump feed (normal segment
        // boundary): keep the ahead downloads building the lead instead of
        // cancelling them every segment (1.0.52b connection churn).
        let flowing = (feeds[key]?.progress.received ?? 0) > 0
        if !flowing { cancelBulkLocked(exceptKey: key) }
        cancelSpeculationLocked(except: key)
        lock.unlock()
        flushGateNotify()
        stvDiag("urgent player request key=\(key.prefix(8)) index=\(target.map(String.init) ?? "miss")")
    }

    /// Target segment relay ended. If it actually completed and the buffer has not yet
    /// run two segments ahead, the gate hands over seamlessly to the next segment instead
    /// of releasing to bulk and re-urgenting on the player's next request — that
    /// release/restart churn cancelled partial downloads every segment. Release happens
    /// when the buffer is ahead, the segment failed/was abandoned, or the list ends.
    func endUrgentExclusive(for key: String) {
        var handover: String?
        lock.lock()
        let mine = urgentUntil != nil && (urgentKey == nil || urgentKey == key)
        if mine, let i = index[key], urgentKey == key {
            let completed = sizes[i] != nil
                || feeds[key].map { $0.progress.expected > 0 && Int64($0.progress.received) >= $0.progress.expected } ?? false
            let next = i + 1
            let bufferAhead = units.indices.contains(next) && units.indices.contains(next + 1)
                && sizes[next] != nil && sizes[next + 1] != nil
            // Steady state (1.0.52b): next segment already cached or flowing
            // via the chain — release the gate so the pump builds a
            // multi-segment lead. Handing the gate segment-to-segment held
            // it almost permanently and prefetch never got ahead.
            let nextFlowingOrCached = units.indices.contains(next)
                && (sizes[next] != nil || (feeds[units[next].key]?.progress.received ?? 0) > 0
                    || urgentChainKeys.contains(units[next].key))
            if completed, nextFlowingOrCached, !bufferAhead {
                clearUrgentLocked()
            } else if completed, units.indices.contains(next), !bufferAhead, start <= next {
                handover = units[next].key
                // Seamless transfer: same gate, new target, fresh progress window. The
                // chain for the new target starts on its first byte (or immediately if
                // it is already cached / flowing).
                let nextCached = sizes[next] != nil
                let nextFlowing = (feeds[units[next].key]?.progress.received ?? 0) > 0
                beginUrgentLocked(key: units[next].key)
                if nextCached || nextFlowing {
                    urgentFirstByteSeen = false   // noteUrgentFirstByte re-checks under lock
                }
            } else {
                clearUrgentLocked()
            }
        } else if mine {
            clearUrgentLocked()
        }
        lock.unlock()
        if let handover {
            stvDiag("urgent gate handover \(key.prefix(8)) -> \(handover.prefix(8))")
            flushGateNotify()
            // Already-cached/flowing next segment: chain its successors right away.
            let flowing: Bool = lock.withLock {
                guard let j = index[handover] else { return false }
                return sizes[j] != nil || (feeds[handover]?.progress.received ?? 0) > 0
            }
            if flowing { noteUrgentFirstByte(for: handover) }
        } else if mine {
            stvDiag("urgent exclusive released key=\(key.prefix(8))")
            Self.pumpAll()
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
        urgentTrickleRetries = [:]
        partials = [:]; partialOrder = []; tailFeeds = [:]
        speculativeKey = nil
        speculativeNextKey = nil
        pendingSeekPosition = nil
        pendingSpeculativePosition = nil
        clearUrgentLocked()
        inFlight.values.forEach { $0.task.cancel() }; inFlight = [:]
        let running = feeds.values
        feeds = [:]
        lock.unlock()
        running.forEach { $0.cancel() }
        Self.pumpAll()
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
    func follow(_ unit: PrefetchUnit, urgent: Bool = false, priority: Float? = nil,
                speculative: Bool = false) -> SegmentFeed? {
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
            // Joining a flowing chain/pump feed at a normal segment boundary
            // is not a seek: cancelling the ahead downloads here every
            // segment was the steady-state churn that kept the lead at zero
            // (1.0.52b). A cold target (seek / stall) still gets absolute
            // priority over all bulk, chain of a previous target included.
            let joiningFlowing = (feeds[unit.key]?.progress.received ?? 0) > 0
            if !joiningFlowing {
                cancelBulkLocked(exceptKey: unit.key)
                for key in Array(feeds.keys) where key != unit.key && !urgentChainKeys.contains(key) {
                    if let j = index[key], let t = target, j < t || j > t + 2 {
                        feeds[key]?.cancelIfUnread()
                    }
                }
            }
            cancelSpeculationLocked(except: unit.key)
            stvDiag("urgent follow \(stvDiagTarget(unit.url)) index=\(target.map(String.init) ?? "miss") pumpInFlight=\(inFlight.count)")
        } else if let until = urgentUntil, until > Date(), urgentKey != unit.key,
                  !urgentChainKeys.contains(unit.key), !speculative {
            // A pump task started before the exclusive state must not open a competing download
            // now. Returning nil makes the pump task abort instead of falling back to `fetch`.
            // Chain segments (target+1/+2 after the target's first byte) are exempt.
            lock.unlock()
            return nil
        } else if !urgent, !urgentChainKeys.contains(unit.key), Self.gateActive(excluding: ObjectIdentifier(self)) {
            // Another stream's seek target owns the CDN (global gate).
            lock.unlock()
            return nil
        }
        // Retained partial: the player's relay Range-resumes it; opening a
        // whole-segment feed here (pump, chain, commit-immediately) would
        // re-download bytes already in hand (1.0.45).
        if partials[unit.key] != nil || tailFeeds[unit.key] != nil {
            lock.unlock(); flushGateNotify(); return nil
        }
        guard let open else { lock.unlock(); flushGateNotify(); return nil }
        if let f = feeds[unit.key], !f.hasFailed, !f.isAbandoned {
            if urgent { f.boostPriority() }
            else if let priority, !f.hasReaders { f.setPriority(priority) }
            lock.unlock()
            flushGateNotify()
            stvDiag("follow join \(stvDiagTarget(unit.url)) urgent=\(urgent)")
            return f
        }
        let feed = (urgent ? (openUrgent ?? open) : open)(unit, headers)
        if !urgent, let priority { feed.setPriority(priority) }
        feeds[unit.key] = feed
        let i = index[unit.key]
        lock.unlock()
        flushGateNotify()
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
                if self.speculativeKey == unit.key { self.speculativeKey = nil }
                if self.speculativeNextKey == unit.key { self.speculativeNextKey = nil }
                if let d, cacheable, let i {
                    self.sizes[i] = d.count
                    // Trickle budget kept even after completion (1.0.45):
                    // clearing it let a later relay cancel the same segment
                    // past the shared cap.
                }
                if d != nil, !cacheable, let i { self.failures[i, default: 0] += 1 }
            }
            if d != nil, !cacheable {
                stvDiag("segment not cached (mime=\(feed.mime ?? "-") bytes=\(d?.count ?? 0)) \(stvDiagTarget(unit.url))")
            }
            if d != nil {
                // Target complete: s+2 may start now (chain deferral), then hand
                // the gate on (or release it) instead of leaving it held.
                if self.urgentTargetKey == unit.key {
                    self.evaluateChain(for: unit.key)
                    self.endUrgentExclusive(for: unit.key)
                }
                self.pump()
            } else {
                // Failed feed may have been the scrub warm-up holding the
                // pump paused; pump() re-checks gate/speculation itself.
                self.pump()
            }
        }
        watchTrickle(unit, feed)
        return feed
    }

    /// Trickle watchdog for urgent/chain feeds (1.0.42): a download sustaining less than
    /// the segment bitrate for the whole window is cancelled so the relay retries on a
    /// fresh connection (Range resume) instead of trickling forever below playback rate.
    /// Bounded by the shared per-segment budget (`claimTrickleCancel`).
    private func watchTrickle(_ unit: PrefetchUnit, _ feed: SegmentFeed) {
        Task { [weak self] in
            var tracker = RelayPacing.RecentRateTracker()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !feed.isFinished, !feed.hasFailed, !feed.isAbandoned else { return }
                // Only the segment the player is waiting on (1.0.52b): a
                // chain segment's rate is depressed by design (it shares
                // with the target) and cancelling it discards its bytes —
                // there is no partial retention for chain feeds — so the
                // lead was repeatedly thrown away and re-downloaded.
                let relevant: Bool = self.lock.withLock { self.urgentKey == unit.key }
                guard relevant else { return }
                let progress = feed.progress
                guard feed.firstByteAge != nil else { continue }
                let required = RelayPacing.requiredBytesPerSecond(
                    segmentBytes: progress.expected, segmentDuration: unit.duration)
                // Recent rate only (1.0.45): the cumulative average cancelled
                // downloads that had already recovered.
                guard let recent = tracker.record(received: progress.received),
                      RelayPacing.isTrickleRecent(received: progress.received, expected: progress.expected,
                                                  recentBytes: recent.bytes, recentElapsed: recent.elapsed,
                                                  requiredBytesPerSecond: required) else { continue }
                // Shared budget with the relay (1.0.43): whoever claims first
                // cancels; once spent, nobody cancels this segment again —
                // the download is left to finish, never truncated (1.0.45).
                guard self.claimTrickleCancel(for: unit.key) else { return }
                stvDiag("trickle cancel \(stvDiagTarget(unit.url)) received=\(progress.received)/\(progress.expected) recent=\(recent.bytes)B/\(String(format: "%.1f", recent.elapsed))s")
                self.dropFeed(for: unit.key, feed)
                feed.cancel()
                return
            }
        }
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
        // Scrub warm-up owns the CDN until it lands or is abandoned
        // (1.0.52b); pump resumes from speculation completion/cancel.
        if speculativeKey != nil { lock.unlock(); return }
        // Urgent-exclusive: a seek target is waiting on the CDN; start no bulk prefetch until
        // the target segment completes / the no-progress watchdog fires (release re-pumps all).
        if let until = urgentUntil {
            if until > Date() { lock.unlock(); return }
            // Expiry alone does not release while a relay is still reading the target:
            // the timer renews `urgentUntil`, so reaching here with an active relay means
            // the timer is gone — re-arm instead of letting bulk back in mid-relay.
            let feed = urgentKey.flatMap { feeds[$0] }
            if let feed, !feed.hasFailed, !feed.isAbandoned, !feed.isFinished {
                beginUrgentLocked(key: urgentKey)
                lock.unlock()
                flushGateNotify()
                return
            }
            clearUrgentLocked()
            DispatchQueue.global(qos: .utility).async { Self.pumpAll() }
        }
        if Self.gateActive(excluding: ObjectIdentifier(self)) { lock.unlock(); return }
        if PrefetchStore.recentFreeSpace() < BufferSettings.lowStorage {
            lowStorage = true; lock.unlock()
            store.trimLater(to: 0); return
        }
        let known = sizes.values
        let estimate = known.isEmpty ? 1_500_000 : known.reduce(0, +) / known.count
        // Segments being tail-resumed or holding a retained partial are
        // excluded: pump would duplicate their download (1.0.45).
        // Failure skip decays at the playhead (1.0.52b): a segment that
        // failed twice far ahead must be retried as playback approaches,
        // or it becomes a permanent hole the player hits cold.
        var skip = Set(failures.filter { $0.value >= 2 && $0.key > start + 1 }.keys)
        for (j, u) in units.enumerated() where partials[u.key] != nil || tailFeeds[u.key] != nil {
            skip.insert(j)
        }
        let picks = PrefetchPlanner.next(start: start, count: units.count, sizes: sizes, inFlight: Set(inFlight.keys),
                                         budget: budget, concurrency: BufferSettings.concurrency, estimate: estimate,
                                         skip: skip)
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
                        // Graded priority by distance (1.0.52b): nearest
                        // segment first, far lead last.
                        let dist = max(0, i - (self?.startSnapshot ?? i))
                        let prio: Float = dist == 0 ? 0.6 : dist == 1 ? 0.5 : 0.4
                        guard let feed = self?.follow(u, priority: prio) else { throw CancellationError() }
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
