import XCTest
import AVFoundation
@testable import STV

final class PrefetchTests: XCTestCase {
    private func units(_ n: Int, dur: Double = 6) -> [PrefetchUnit] {
        (0..<n).map { PrefetchUnit(key: "k\($0)", url: URL(string: "https://x/\($0).ts")!, range: nil, start: Double($0) * dur, duration: dur) }
    }

    func testPlannerStopsAtBudgetAndRespectsConcurrency() {
        // 10 MB budget, 2 MB estimate → at most 5 units, but only 3 slots.
        let picks = PrefetchPlanner.next(start: 0, count: 100, sizes: [:], inFlight: [], budget: 10_000_000, concurrency: 3, estimate: 2_000_000)
        XCTAssertEqual(picks, [0, 1, 2])
        // 4 cached (8 MB ahead) + nothing in flight → one more unit fills the budget.
        let sizes = [0: 2_000_000, 1: 2_000_000, 2: 2_000_000, 3: 2_000_000]
        XCTAssertEqual(PrefetchPlanner.next(start: 0, count: 100, sizes: sizes, inFlight: [], budget: 10_000_000, concurrency: 3, estimate: 2_000_000), [4])
        // Budget reached → nothing.
        XCTAssertEqual(PrefetchPlanner.next(start: 0, count: 100, sizes: sizes.merging([4: 2_000_000]) { a, _ in a }, inFlight: [],
                                            budget: 10_000_000, concurrency: 3, estimate: 2_000_000), [])
        // In-flight downloads count toward the budget and the concurrency.
        XCTAssertEqual(PrefetchPlanner.next(start: 0, count: 100, sizes: [:], inFlight: [0, 1], budget: 10_000_000, concurrency: 3, estimate: 2_000_000), [2])
    }

    func testPlannerOnlyCountsBytesAheadOfPlayheadAndSkipsFailures() {
        let sizes = Dictionary(uniqueKeysWithValues: (0..<10).map { ($0, 1_000_000) })
        // After a seek to unit 50, the 10 MB behind the playhead do not count.
        XCTAssertEqual(PrefetchPlanner.next(start: 50, count: 100, sizes: sizes, inFlight: [], budget: 3_000_000, concurrency: 3, estimate: 1_000_000), [50, 51, 52])
        XCTAssertEqual(PrefetchPlanner.next(start: 50, count: 100, sizes: [:], inFlight: [], budget: 3_000_000, concurrency: 3, estimate: 1_000_000, skip: [51]), [50, 52, 53])
        XCTAssertEqual(PrefetchPlanner.next(start: 98, count: 100, sizes: [:], inFlight: [], budget: 50_000_000, concurrency: 3, estimate: 1), [98, 99])
        // Hole at the playhead (1.0.52b): bytes beyond the hole do not count
        // toward the budget, so the hole itself is picked.
        let hole = PrefetchPlanner.next(start: 0, count: 100, sizes: [1: 10_000_000, 2: 10_000_000],
                                        inFlight: [], budget: 10_000_000, concurrency: 3, estimate: 1_000_000)
        XCTAssertTrue(hole.contains(0), "pump did not fill the playhead hole")
        XCTAssertEqual(PrefetchPlanner.next(start: 0, count: 100, sizes: [:], inFlight: [], budget: 0, concurrency: 3, estimate: 1), [])
    }

    func testStartIndexAndStatus() {
        let u = units(10)
        XCTAssertEqual(PrefetchPlanner.startIndex(u, time: 0), 0)
        XCTAssertEqual(PrefetchPlanner.startIndex(u, time: 13), 2)
        XCTAssertEqual(PrefetchPlanner.startIndex(u, time: 999), 9)
        let s = PrefetchPlanner.status(u, start: 2, sizes: [2: 5, 3: 5, 5: 5, 0: 100])
        XCTAssertEqual(s.bytes, 15)
        XCTAssertEqual(s.until, 24)   // contiguous 2,3 → 4*6
    }

    func testHLSMediaParse() {
        let pl = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXTINF:6.0,
        seg0.ts
        #EXTINF:5.5,
        https://cdn.example/seg1.ts?a=1
        #EXT-X-ENDLIST
        """
        let u = HLSMedia.parse(pl, base: URL(string: "https://h.example/v/index.m3u8")!)!
        XCTAssertEqual(u.count, 2)
        XCTAssertEqual(u[0].url.absoluteString, "https://h.example/v/seg0.ts")
        XCTAssertEqual(u[1].start, 6)
        XCTAssertEqual(u[0].key, PrefetchStore.segmentKey(URL(string: "https://h.example/v/seg0.ts")!))
        XCTAssertNil(HLSMedia.parse("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n", base: URL(string: "https://h/")!))
    }

    func testRangeParsingAndChunks() {
        XCTAssertEqual(LocalHLSProxy.parseRange("bytes=0-1", length: 100), 0...1)
        XCTAssertEqual(LocalHLSProxy.parseRange("bytes=10-", length: 100), 10...99)
        XCTAssertEqual(LocalHLSProxy.parseRange("bytes=-20", length: 100), 80...99)
        XCTAssertEqual(LocalHLSProxy.parseRange("bytes=90-500", length: 100), 90...99)
        XCTAssertNil(LocalHLSProxy.parseRange("bytes=200-", length: 100))
        XCTAssertEqual(LocalHLSProxy.chunks(covering: 3_000_000...5_000_000, chunk: 2_097_152), 1...2)
    }

    func testStoreLRUTrim() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString)")
        let s = PrefetchStore(root: dir)
        s.put("t", "a", Data(count: 1000)); Thread.sleep(forTimeInterval: 1.1)
        s.put("t", "b", Data(count: 1000)); Thread.sleep(forTimeInterval: 1.1)
        _ = s.get("t", "a")                           // touch: a is now newer than b
        s.put("t", "c", Data(count: 1000))
        XCTAssertEqual(s.totalBytes(), 3000)
        XCTAssertEqual(s.trim(to: 2000), 1000)
        XCTAssertNil(s.get("t", "b"), "least recently used goes first")
        XCTAssertNotNil(s.get("t", "a")); XCTAssertNotNil(s.get("t", "c"))
        s.remove("t"); XCTAssertEqual(s.totalBytes(), 0)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Seek / urgent-exclusive (1.0.40)

    /// Fetch gate: every fetch parks until released, recording start order.
    private final class FetchGate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var startedKeys: [String] = []
        var started: [String] { lock.withLock { startedKeys } }
        func wait(key: String) async {
            lock.withLock { startedKeys.append(key) }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.withLock { waiters.append(c) }
            }
        }
        func release(_ n: Int) {
            let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
                let take = Array(waiters.prefix(n))
                waiters.removeFirst(take.count)
                return take
            }
            ready.forEach { $0.resume() }
        }
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func gatedPrefetcher(_ gate: FetchGate, exclusive: TimeInterval = 30) -> Prefetcher {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString)")
        return Prefetcher(token: "t", budget: 100_000_000, headers: [:], store: PrefetchStore(root: dir),
                          urgentExclusiveSeconds: exclusive) { unit, _ in
            await gate.wait(key: unit.key)
            return Data(count: 1000)
        }
    }

    /// Urgent cancels bulk prefetch and the cancelled tasks' late finish must not restart it:
    /// pump stays blocked until the exclusive state is released.
    func testUrgentExclusiveBlocksPumpRestartAndStaleFinishIsIgnored() async {
        let gate = FetchGate()
        let pf = gatedPrefetcher(gate)
        let u = units(10)
        pf.setUnits(u)
        await waitUntil { gate.started.count == 3 }
        XCTAssertEqual(gate.started, ["k0", "k1", "k2"])
        XCTAssertEqual(pf.inFlightCount, 3)

        _ = pf.follow(u[5], urgent: true)   // no feed opener: urgent bookkeeping still runs
        XCTAssertTrue(pf.urgentActive)
        XCTAssertEqual(pf.inFlightCount, 0)

        gate.release(3)                     // cancelled fetches return; their finish is stale
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(gate.started, ["k0", "k1", "k2"], "stale finish restarted bulk prefetch during urgent-exclusive")
        XCTAssertEqual(pf.inFlightCount, 0)
        XCTAssertEqual(pf.failureCount(0), 0, "cancelled task counted as failure")
        XCTAssertEqual(pf.failureCount(1), 0)
        XCTAssertTrue(pf.urgentActive)

        pf.endUrgentExclusive(for: "k5")    // target relay completed: pump resumes
        await waitUntil { gate.started.count == 6 }
        XCTAssertEqual(Array(gate.started.suffix(3)), ["k0", "k1", "k2"])
        pf.stop(); gate.release(100)
    }

    /// Cancel + restart at the same index: the old task finishing late must not clear the new
    /// task's in-flight record, count a failure, or pump extra work past the concurrency limit.
    func testStaleFinishDoesNotClearRestartedTask() async {
        let gate = FetchGate()
        let pf = gatedPrefetcher(gate)
        pf.setUnits(units(10))
        await waitUntil { gate.started.count == 3 }
        pf.setPaused(true)
        pf.setPaused(false)
        await waitUntil { gate.started.count == 6 }
        XCTAssertEqual(pf.inFlightCount, 3)

        gate.release(3)                     // the cancelled originals finish late
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(pf.inFlightCount, 3, "stale finish cleared the restarted tasks")
        XCTAssertEqual(gate.started.count, 6, "stale finish pumped extra downloads")
        XCTAssertEqual(pf.failureCount(0), 0)
        XCTAssertEqual(pf.failureCount(1), 0)
        pf.stop(); gate.release(100)
    }

    /// The exclusive state always expires, so a hung seek target cannot starve prefetch forever.
    func testUrgentExclusiveExpiresAndPumpResumes() async {
        let gate = FetchGate()
        let pf = gatedPrefetcher(gate, exclusive: 0.3)
        let u = units(10)
        pf.setUnits(u)
        await waitUntil { gate.started.count == 3 }
        _ = pf.follow(u[5], urgent: true)
        gate.release(3)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(gate.started.count, 3, "pump restarted before exclusive expiry")
        await waitUntil(3) { gate.started.count >= 6 }
        XCTAssertGreaterThanOrEqual(gate.started.count, 6, "pump did not resume after exclusive expiry")
        pf.stop(); gate.release(100)
    }

    /// A fresh unit list re-aims prefetch at the current playhead, not a stale index.
    func testSetUnitsReaimsAtPosition() async {
        let gate = FetchGate()
        let pf = gatedPrefetcher(gate)
        pf.setPosition(36)                  // unit 6 of 6-second units, before units are known
        pf.setUnits(units(10))
        await waitUntil { gate.started.count == 3 }
        XCTAssertEqual(gate.started, ["k6", "k7", "k8"])
        pf.stop(); gate.release(100)
    }

    /// Empty / error-page bodies must never be served from or stored into the segment cache.
    func testCachePoisoningGuards() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString)")
        let store = PrefetchStore(root: dir)
        store.put("t", "empty", Data())
        XCTAssertNil(store.get("t", "empty"))
        let file = dir.appendingPathComponent("t").appendingPathComponent("poisoned")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        XCTAssertNil(store.get("t", "poisoned"), "empty cached file served as a hit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "poisoned entry not dropped")
        try? FileManager.default.removeItem(at: dir)

        XCTAssertFalse(stvIsCacheableSegment(Data(), mime: "video/mp2t"))
        XCTAssertFalse(stvIsCacheableSegment(Data(count: 10), mime: "text/html; charset=utf-8"))
        XCTAssertFalse(stvIsCacheableSegment(Data(count: 10), mime: "application/json"))
        XCTAssertFalse(stvIsCacheableSegment(Data(count: 10), mime: "text/plain"))
        XCTAssertTrue(stvIsCacheableSegment(Data(count: 10), mime: "text/plain", strictText: false))
        XCTAssertTrue(stvIsCacheableSegment(Data(count: 10), mime: "video/mp2t"))
        XCTAssertTrue(stvIsCacheableSegment(Data(count: 10), mime: nil))
    }


    /// Segment identity drops the query token: a re-resolved playlist with rotated tokens
    /// has identical keys, so setUnits does not tear down in-flight work or the cache.
    func testSegmentKeyIgnoresTokenQueryAndSetUnitsKeepsWork() async {
        let base = URL(string: "https://h.example/v/index.m3u8")!
        let a = HLSMedia.parse("#EXTM3U\n#EXTINF:6,\nseg0.ts?token=AAA\n#EXTINF:6,\nseg1.ts?token=AAA\n", base: base)!
        let b = HLSMedia.parse("#EXTM3U\n#EXTINF:6,\nseg0.ts?token=BBB\n#EXTINF:6,\nseg1.ts?token=BBB\n", base: base)!
        XCTAssertEqual(a.map(\.key), b.map(\.key))
        XCTAssertNotEqual(a[0].url, b[0].url)
        // Same path reused with per-segment query stays distinct, resolved by exact URL.
        let dup = HLSMedia.parse("#EXTM3U\n#EXTINF:6,\ns.ts?n=0\n#EXTINF:6,\ns.ts?n=1\n", base: base)!
        XCTAssertNotEqual(dup[0].key, dup[1].key)

        let gate = FetchGate()
        let pf = gatedPrefetcher(gate)
        pf.setUnits(a)
        await waitUntil { gate.started.count == 2 }
        pf.setUnits(b)                      // token rotation only
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(gate.started.count, 2, "token rotation restarted prefetch")
        XCTAssertEqual(pf.inFlightCount, 2)
        XCTAssertEqual(pf.resolveUnit(upstream: b[1].url).key, b[1].key)
        pf.stop(); gate.release(100)
    }

    /// setUnits (rendition/variant playlist) must not clear the seek target's exclusivity.
    func testSetUnitsDoesNotClearUrgent() async {
        let gate = FetchGate()
        let pf = gatedPrefetcher(gate)
        let u = units(10)
        pf.setUnits(u)
        await waitUntil { gate.started.count == 3 }
        _ = pf.follow(u[5], urgent: true)
        XCTAssertTrue(pf.urgentActive)
        pf.setUnits(units(8, dur: 4))       // different list arrives mid-seek
        XCTAssertTrue(pf.urgentActive, "setUnits cleared urgent-exclusive")
        gate.release(3)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(gate.started.count, 3, "pump restarted while urgent after setUnits")
        pf.endUrgentExclusive(for: "k5")
        pf.stop(); gate.release(100)
    }

    /// Global gate: one stream's seek target pauses every other prefetcher's pump
    /// (next-episode preload included) and cancels its bulk downloads; release re-pumps all.
    func testGlobalUrgentGateBlocksOtherPrefetchers() async {
        let gate1 = FetchGate(), gate2 = FetchGate()
        let pf1 = gatedPrefetcher(gate1)
        let pf2 = gatedPrefetcher(gate2)
        let u = units(10)
        pf2.setUnits(u)
        await waitUntil { gate2.started.count == 3 }
        pf1.setUnits(u)
        await waitUntil { gate1.started.count == 3 }
        _ = pf1.follow(u[5], urgent: true)  // seek target on stream 1
        XCTAssertTrue(Prefetcher.urgentGateActive)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(pf2.inFlightCount, 0, "other prefetcher's bulk work not cancelled by gate")
        gate2.release(3)                    // stale finishes must not restart pf2's pump
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(gate2.started.count, 3, "other prefetcher pumped during global gate")
        pf1.endUrgentExclusive(for: "k5")   // target segment complete
        await waitUntil { gate2.started.count >= 6 }
        XCTAssertGreaterThanOrEqual(gate2.started.count, 6, "gate release did not re-pump others")
        pf1.stop(); pf2.stop(); gate1.release(100); gate2.release(100)
    }

    // MARK: 1.0.42 decisive seek fixes

    /// A: gate held while a relay is active even with no progress (head retry 5 s + 8 s
    /// outlasts the old 9 s window); released only with no relay + no progress, or 120 s cap.
    func testUrgentGatePolicyHoldsDuringActiveRelay() {
        XCTAssertFalse(UrgentGatePolicy.shouldRelease(
            elapsedSinceBegin: 13, elapsedSinceProgress: 13, noProgressWindow: 9, hasActiveRelay: true),
            "bulk released mid head-retry")
        XCTAssertTrue(UrgentGatePolicy.shouldRelease(
            elapsedSinceBegin: 13, elapsedSinceProgress: 9, noProgressWindow: 9, hasActiveRelay: false))
        XCTAssertFalse(UrgentGatePolicy.shouldRelease(
            elapsedSinceBegin: 13, elapsedSinceProgress: 3, noProgressWindow: 9, hasActiveRelay: false))
        XCTAssertTrue(UrgentGatePolicy.shouldRelease(
            elapsedSinceBegin: 120, elapsedSinceProgress: 0, noProgressWindow: 9, hasActiveRelay: true),
            "hard cap must still release")
        // 1.0.45: commit-pending and tail-resume hold the gate too.
        XCTAssertFalse(UrgentGatePolicy.shouldRelease(
            elapsedSinceBegin: 13, elapsedSinceProgress: 13, noProgressWindow: 9,
            hasActiveRelay: false, hasCommitPending: true),
            "bulk released while a committed seek awaited its player request")
        XCTAssertFalse(UrgentGatePolicy.shouldRelease(
            elapsedSinceBegin: 13, elapsedSinceProgress: 13, noProgressWindow: 9,
            hasActiveRelay: false, hasTailActive: true),
            "bulk released during tail-resume")
    }

    /// A: a same-key retry renews the no-progress window instead of inheriting the
    /// original begin time.
    func testUrgentRetrySameKeyRenewsWindow() async {
        let gate = FetchGate()
        let pf = gatedPrefetcher(gate, exclusive: 0.4)
        let u = units(10)
        pf.setUnits(u)
        await waitUntil { gate.started.count == 3 }
        _ = pf.follow(u[5], urgent: true)
        gate.release(3)
        try? await Task.sleep(nanoseconds: 250_000_000)
        _ = pf.follow(u[5], urgent: true)   // head retry, same key
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(pf.urgentActive, "same-key retry did not renew the urgent window")
        await waitUntil(3) { !pf.urgentActive }
        XCTAssertFalse(pf.urgentActive, "gate never released with no active relay")
        pf.stop(); gate.release(100)
    }

    /// B: a seek jump cancels bulk inside the old [s, s+2) window too, and stale
    /// finishes do not restart it while the gate is held.
    func testSeekJumpCancelsWindowBulk() async {
        let gate = FetchGate()
        let pf = gatedPrefetcher(gate)
        pf.setUnits(units(20))
        await waitUntil { gate.started.count == 3 }
        XCTAssertEqual(gate.started, ["k0", "k1", "k2"])
        pf.setPosition(36)                  // jump to unit 6
        XCTAssertTrue(pf.urgentActive)
        XCTAssertEqual(pf.urgentTargetKey, "k6")
        XCTAssertEqual(pf.inFlightCount, 0, "window bulk survived the seek jump")
        gate.release(3)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(gate.started.count, 3, "bulk restarted during urgent-exclusive")
        pf.endUrgentExclusive(for: "k6")    // not completed: plain release, pump at new start
        await waitUntil { gate.started.count == 6 }
        XCTAssertEqual(Array(gate.started.suffix(3)), ["k6", "k7", "k8"])
        pf.stop(); gate.release(100)
    }

    /// C (deferred chain, 1.0.43): the target's first byte alone opens no chain —
    /// s+1 waits for the target to be half in, s+2 for it to complete — and the
    /// gate is not released to bulk meanwhile.
    func testUrgentChainAndGateHandover() async {
        let gate = FetchGate()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString)")
        let store = PrefetchStore(root: dir)
        let pf = Prefetcher(token: "t", budget: 100_000_000, headers: [:], store: store,
                            urgentExclusiveSeconds: 30) { unit, _ in
            await gate.wait(key: unit.key)
            return Data(count: 1000)
        }
        let u = units(20)
        pf.setUnits(u)
        await waitUntil { gate.started.count == 3 }
        _ = pf.follow(u[5], urgent: true)
        gate.release(3)
        pf.noteUrgentFirstByte(for: "k5")
        XCTAssertEqual(pf.urgentChainKeySet, [], "chain started on first byte, splitting bandwidth")
        XCTAssertEqual(pf.urgentChainStageSnapshot, 0)
        XCTAssertTrue(pf.urgentActive, "first byte released the gate to bulk")
        // First frame on screen: s+1 may start, s+2 still waits (1.0.45).
        pf.noteUrgentFirstFrame()
        XCTAssertEqual(pf.urgentChainKeySet, ["k6"], "s+1 did not start at first frame, or s+2 started early")
        XCTAssertEqual(pf.urgentChainStageSnapshot, 1)
        // Target complete: s+2 may start now.
        store.put("t", "k5", Data(count: 1000)); _ = pf.cached("k5")
        pf.noteUrgentFirstByte(for: "k5")
        XCTAssertEqual(pf.urgentChainKeySet, ["k6", "k7"])
        XCTAssertEqual(pf.urgentChainStageSnapshot, 2)
        XCTAssertTrue(pf.urgentActive, "chain completion released the gate to bulk")
        pf.stop(); gate.release(100)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Chain thresholds (1.0.52b): s+1 at rendered/completed, or half-in
    /// with rate headroom; half-in without headroom still waits. s+2 at
    /// completion or s+1 half-in with headroom.
    func testSeekChainPolicyDefersSecondSegment() {
        XCTAssertFalse(SeekChainPolicy.shouldStartNext(completed: false, firstFrameSeen: false),
                       "no progress must not open the chain")
        XCTAssertFalse(SeekChainPolicy.shouldStartNext(completed: false, firstFrameSeen: false,
                                                       receivedFraction: 0.6, rateHeadroom: false),
                       "half-in without headroom must not split the CDN")
        XCTAssertTrue(SeekChainPolicy.shouldStartNext(completed: false, firstFrameSeen: false,
                                                      receivedFraction: 0.5, rateHeadroom: true))
        XCTAssertTrue(SeekChainPolicy.shouldStartNext(completed: false, firstFrameSeen: true))
        XCTAssertTrue(SeekChainPolicy.shouldStartNext(completed: true, firstFrameSeen: false))
        XCTAssertFalse(SeekChainPolicy.shouldStartSecond(completed: false))
        XCTAssertTrue(SeekChainPolicy.shouldStartSecond(completed: true))
        XCTAssertTrue(SeekChainPolicy.shouldStartSecond(completed: false,
                                                        nextReceivedFraction: 0.5, nextRateHeadroom: true))
        // Headroom: 6 MB / 6 s segment needs 1 MB/s; 1.25x sustained.
        XCTAssertTrue(SeekChainPolicy.hasRateHeadroom(received: 3_000_000, expected: 6_000_000,
                                                      duration: 6, firstByteAge: 2))
        XCTAssertFalse(SeekChainPolicy.hasRateHeadroom(received: 2_000_000, expected: 6_000_000,
                                                       duration: 6, firstByteAge: 2))
        XCTAssertFalse(SeekChainPolicy.hasRateHeadroom(received: 3_000_000, expected: 6_000_000,
                                                       duration: 6, firstByteAge: 0.5),
                       "too-early sample must not claim headroom")
    }

    /// Range-parallel gating (1.0.52b): only observed-206 + token-reusable
    /// hosts, slices cover the remainder contiguously, refusals disable.
    func testRangeParallelPolicy() {
        XCTAssertFalse(RangeParallelPolicy.shouldEnable(observed206: false, tokenReusable: true,
                                                        disabled: false, knownBytes: 4_000_000, prefixBytes: 1_000_000))
        XCTAssertFalse(RangeParallelPolicy.shouldEnable(observed206: true, tokenReusable: false,
                                                        disabled: false, knownBytes: 4_000_000, prefixBytes: 1_000_000))
        XCTAssertFalse(RangeParallelPolicy.shouldEnable(observed206: true, tokenReusable: true,
                                                        disabled: true, knownBytes: 4_000_000, prefixBytes: 1_000_000))
        XCTAssertFalse(RangeParallelPolicy.shouldEnable(observed206: true, tokenReusable: true,
                                                        disabled: false, knownBytes: 1_500_000, prefixBytes: 1_000_000),
                       "small remainder stays single-stream")
        XCTAssertTrue(RangeParallelPolicy.shouldEnable(observed206: true, tokenReusable: true,
                                                       disabled: false, knownBytes: 4_000_000, prefixBytes: 1_000_000))
        let slices = RangeParallelPolicy.slices(total: 4_000_000, prefix: 1_000_000)
        XCTAssertEqual(slices.count, 3)
        XCTAssertEqual(slices.first?.lowerBound, 1_000_000)
        XCTAssertEqual(slices.last?.upperBound, 3_999_999)
        for i in 1..<slices.count {
            XCTAssertEqual(slices[i].lowerBound, slices[i - 1].upperBound + 1, "slices must be contiguous")
        }
        XCTAssertTrue(RangeParallelPolicy.disablesHost(statusCode: 403))
        XCTAssertTrue(RangeParallelPolicy.disablesHost(statusCode: 429))
        XCTAssertTrue(RangeParallelPolicy.disablesHost(statusCode: 200))
        XCTAssertFalse(RangeParallelPolicy.disablesHost(statusCode: 206))
    }

    /// Shared trickle budget (1.0.43): prefetcher watchdog + relay together may
    /// cancel a segment at most twice per urgent episode; claiming a cancel of
    /// the urgent target pauses the chain so the retry is observed alone.
    func testTrickleCancelBudgetSharedAndPausesChain() async {
        XCTAssertTrue(TrickleCancelBudgetPolicy.canCancel(used: 0))
        XCTAssertTrue(TrickleCancelBudgetPolicy.canCancel(used: 1))
        XCTAssertFalse(TrickleCancelBudgetPolicy.canCancel(used: 2))
        XCTAssertEqual(TrickleCancelBudgetPolicy.maxCancels, RelayPacing.maxTrickleRetries)

        let gate = FetchGate()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString)")
        let store = PrefetchStore(root: dir)
        let pf = Prefetcher(token: "t", budget: 100_000_000, headers: [:], store: store,
                            urgentExclusiveSeconds: 30) { unit, _ in
            await gate.wait(key: unit.key)
            return Data(count: 1000)
        }
        let u = units(20)
        pf.setUnits(u)
        await waitUntil { gate.started.count == 3 }
        _ = pf.follow(u[5], urgent: true)
        gate.release(3)
        store.put("t", "k5", Data(count: 1000)); _ = pf.cached("k5")
        pf.noteUrgentFirstByte(for: "k5")
        XCTAssertEqual(pf.urgentChainKeySet, ["k6", "k7"])
        XCTAssertTrue(pf.claimTrickleCancel(for: "k5"), "first claim (either watchdog) must succeed")
        XCTAssertEqual(pf.urgentChainKeySet, [], "chain not paused before cancelling the target")
        XCTAssertEqual(pf.urgentChainStageSnapshot, 0)
        XCTAssertTrue(pf.claimTrickleCancel(for: "k5"), "second claim must succeed")
        XCTAssertFalse(pf.claimTrickleCancel(for: "k5"), "third cancel exceeds the shared budget")
        XCTAssertEqual(pf.trickleCancelCount(for: "k5"), 2)
        // A different segment has its own budget.
        XCTAssertTrue(pf.claimTrickleCancel(for: "k6"))
        pf.stop(); gate.release(100)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Commit-immediately + speculation bookkeeping (1.0.43): a seek names its
    /// urgent target synchronously (download starts in setPosition, not on the
    /// player's later request); speculation without a feed opener is a no-op.
    func testSetPositionSeekTargetsUrgentImmediately() async {
        let gate = FetchGate()
        let pf = gatedPrefetcher(gate)
        pf.setUnits(units(20))
        await waitUntil { gate.started.count == 3 }
        XCTAssertFalse(pf.speculatePosition(36), "no feed opener: speculation must not pretend")
        XCTAssertNil(pf.speculativeTargetKey)
        pf.cancelSpeculation()
        pf.setPosition(36, seek: true)      // jump to unit 6
        XCTAssertTrue(pf.urgentActive)
        XCTAssertEqual(pf.urgentTargetKey, "k6")
        XCTAssertEqual(pf.inFlightCount, 0, "bulk survived the seek commit")
        gate.release(3)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(gate.started.count, 3, "bulk restarted during urgent-exclusive")
        pf.stop(); gate.release(100)
    }

    func testGateHandoverUntilBufferAhead() async {
        let gate = FetchGate()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString)")
        let store = PrefetchStore(root: dir)
        let pf = Prefetcher(token: "t", budget: 100_000_000, headers: [:], store: store,
                            urgentExclusiveSeconds: 30) { unit, _ in
            await gate.wait(key: unit.key)
            return Data(count: 1000)
        }
        let u = units(20)
        pf.setUnits(u)
        await waitUntil { gate.started.count == 3 }
        _ = pf.follow(u[5], urgent: true)
        gate.release(3)
        store.put("t", "k5", Data(count: 1000)); _ = pf.cached("k5")
        pf.endUrgentExclusive(for: "k5")
        XCTAssertTrue(pf.urgentActive, "gate released instead of handing over")
        XCTAssertEqual(pf.urgentTargetKey, "k6")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(gate.started.count, 3, "bulk pump restarted during handover")
        // Buffer two ahead of k6 (k7+k8 cached): completing k6 releases the gate.
        for k in ["k6", "k7", "k8"] { store.put("t", k, Data(count: 1000)); _ = pf.cached(k) }
        pf.endUrgentExclusive(for: "k6")
        XCTAssertFalse(pf.urgentActive, "gate held after buffer ran ahead")
        pf.stop(); gate.release(100)
        try? FileManager.default.removeItem(at: dir)
    }

    /// D: trickle judged on the recent rate (1.0.45), not the cumulative
    /// average; near-complete, short windows and zero-progress are exempt.
    func testRelayPacingTrickle() {
        // 6 s segment of 6 MB needs 1 MB/s.
        let required = RelayPacing.requiredBytesPerSecond(segmentBytes: 6_000_000, segmentDuration: 6)
        XCTAssertEqual(required, 1_000_000)
        // Recent 1 MB in 4 s = 250 KB/s (< 0.5x required): trickle.
        XCTAssertTrue(RelayPacing.isTrickleRecent(received: 3_000_000, expected: 6_000_000,
                                                  recentBytes: 1_000_000, recentElapsed: 4,
                                                  requiredBytesPerSecond: required))
        // Cumulative average is low (slow start) but recent rate recovered
        // to 1.25 MB/s: NOT a trickle — the old average cancelled this.
        XCTAssertFalse(RelayPacing.isTrickleRecent(received: 3_000_000, expected: 6_000_000,
                                                   recentBytes: 5_000_000, recentElapsed: 4,
                                                   requiredBytesPerSecond: required),
                       "recovered download cancelled on cumulative average")
        // Zero recent bytes is a stall, owned by the body-stall watchdog.
        XCTAssertFalse(RelayPacing.isTrickleRecent(received: 3_000_000, expected: 6_000_000,
                                                   recentBytes: 0, recentElapsed: 4,
                                                   requiredBytesPerSecond: required))
        XCTAssertFalse(RelayPacing.isTrickleRecent(received: 100_000, expected: 6_000_000,
                                                   recentBytes: 100_000, recentElapsed: 2,
                                                   requiredBytesPerSecond: required),
                       "window not yet sustained")
        XCTAssertFalse(RelayPacing.isTrickleRecent(received: 5_500_000, expected: 6_000_000,
                                                   recentBytes: 100_000, recentElapsed: 4,
                                                   requiredBytesPerSecond: required),
                       "nearly complete must not restart")
        XCTAssertEqual(RelayPacing.requiredBytesPerSecond(bandwidthBitsPerSecond: 8_000_000,
                                                          segmentBytes: 0, segmentDuration: 0), 1_000_000)
        XCTAssertEqual(RelayPacing.requiredBytesPerSecond(segmentBytes: 4_000_000, segmentDuration: 0),
                       RelayPacing.fallbackBytesPerSecond)
        XCTAssertNil(RelayPacing.requiredBytesPerSecond(segmentBytes: 48_000, segmentDuration: 0),
                     "small audio segment exempt from fallback floor")
        // 0.6x required rate: slow but nearly keeping up — no cancel
        // (1.0.52b; cancelling here churned normal playback).
        XCTAssertFalse(RelayPacing.isTrickleRecent(received: 3_000_000, expected: 6_000_000,
                                                   recentBytes: 2_400_000, recentElapsed: 4,
                                                   requiredBytesPerSecond: required))
        XCTAssertEqual(RelayPacing.headDeadlineSeconds, 14)
        XCTAssertEqual(RelayPacing.headFirstWindowSeconds, 6)
        XCTAssertEqual(RelayPacing.headHedgeDelaySeconds, 2.5)
        XCTAssertEqual(RelayPacing.tailHeadWindowSeconds, 3)
        XCTAssertEqual(RelayPacing.maxHeadAttempts, 2)
        XCTAssertEqual(RelayPacing.bodyStallSeconds, 8)
        // Tracker: window opens only after the minimum span.
        var tracker = RelayPacing.RecentRateTracker()
        let t0 = Date()
        XCTAssertNil(tracker.record(received: 0, now: t0))
        XCTAssertNil(tracker.record(received: 1_000_000, now: t0.addingTimeInterval(2)))
        let recent = tracker.record(received: 2_000_000, now: t0.addingTimeInterval(4))
        XCTAssertEqual(recent?.bytes, 2_000_000)
        XCTAssertEqual(recent?.elapsed ?? 0, 4, accuracy: 0.01)
    }

    /// Stall recovery order (1.0.45): same-token first; refresh only for
    /// auth failure or zero target bytes.
    func testStallRecoveryPolicy() {
        XCTAssertEqual(StallRecoveryPolicy.decide(stalled: true, deadToken: false,
                                                  targetBytes: 500_000, sameTokenReopensAtPosition: 0),
                       .sameTokenReopen)
        XCTAssertEqual(StallRecoveryPolicy.decide(stalled: true, deadToken: false,
                                                  targetBytes: nil, sameTokenReopensAtPosition: 1),
                       .sameTokenReopen)
        XCTAssertEqual(StallRecoveryPolicy.decide(stalled: true, deadToken: false,
                                                  targetBytes: 0, sameTokenReopensAtPosition: 0),
                       .refreshAddress, "zero target bytes may refresh")
        XCTAssertEqual(StallRecoveryPolicy.decide(stalled: true, deadToken: true,
                                                  targetBytes: 500_000, sameTokenReopensAtPosition: 0),
                       .refreshAddress, "auth failure may refresh")
        XCTAssertEqual(StallRecoveryPolicy.decide(stalled: true, deadToken: false,
                                                  targetBytes: 500_000, sameTokenReopensAtPosition: 2),
                       .fallThrough, "budget spent: no refresh, fall through")
        XCTAssertEqual(StallRecoveryPolicy.decide(stalled: false, deadToken: false,
                                                  targetBytes: 500_000, sameTokenReopensAtPosition: 0),
                       .fallThrough)
    }

    /// Connection-lost recovery (1.0.50): -1004/-1005 (incl. underlying)
    /// and the MPV equivalent retry heal/same-token twice, then refresh,
    /// with backoff; a fourth failure at the same spot falls through.
    func testConnectionLostRecoveryPolicy() {
        XCTAssertTrue(ConnectionLostRecoveryPolicy.isConnectionLost(URLError(.networkConnectionLost)))
        XCTAssertTrue(ConnectionLostRecoveryPolicy.isConnectionLost(URLError(.cannotConnectToHost)))
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: -11800,
                              userInfo: [NSUnderlyingErrorKey: URLError(.networkConnectionLost)])
        XCTAssertTrue(ConnectionLostRecoveryPolicy.isConnectionLost(wrapped),
                      "underlying -1005 must be recognised")
        XCTAssertFalse(ConnectionLostRecoveryPolicy.isConnectionLost(URLError(.timedOut)))
        XCTAssertFalse(ConnectionLostRecoveryPolicy.isConnectionLost(URLError(.fileDoesNotExist)))
        XCTAssertFalse(ConnectionLostRecoveryPolicy.isConnectionLost(nil))
        // MPV equivalent: END_FILE -13 loading failed / -17 unknown format.
        XCTAssertTrue(ConnectionLostRecoveryPolicy.isConnectionLost(
            MPVPlayerEngine.Failure.engine("MPV 播放中断：loading failed (-13)")))
        XCTAssertTrue(ConnectionLostRecoveryPolicy.isConnectionLost(
            MPVPlayerEngine.Failure.engine("MPV 播放错误：unknown format (-17)")))
        XCTAssertFalse(ConnectionLostRecoveryPolicy.isConnectionLost(
            MPVPlayerEngine.Failure.engine("MPV 加载命令失败 (-12)")))
        XCTAssertFalse(ConnectionLostRecoveryPolicy.isConnectionLost(MPVPlayerEngine.Failure.timeout))
        XCTAssertEqual(ConnectionLostRecoveryPolicy.action(retriesAtPosition: 0), .healAndSameTokenReopen)
        XCTAssertEqual(ConnectionLostRecoveryPolicy.action(retriesAtPosition: 1), .healAndSameTokenReopen)
        XCTAssertEqual(ConnectionLostRecoveryPolicy.action(retriesAtPosition: 2), .refreshAddress)
        XCTAssertEqual(ConnectionLostRecoveryPolicy.action(retriesAtPosition: 3), .fallThrough)
        XCTAssertEqual(ConnectionLostRecoveryPolicy.maxRetriesPerPosition, 3)
        XCTAssertEqual(ConnectionLostRecoveryPolicy.delay(retriesAtPosition: 0), 0.5)
        XCTAssertEqual(ConnectionLostRecoveryPolicy.delay(retriesAtPosition: 1), 1.5)
        XCTAssertEqual(ConnectionLostRecoveryPolicy.delay(retriesAtPosition: 2), 3.0)
    }

    /// Partial retention + tail registration (1.0.45): progress sample sees
    /// partial bytes, completed assembly lands in cache/sizes, and the
    /// trickle budget survives gate release across relays.
    func testPartialTailAndBudgetAcrossRelays() async {
        let gate = FetchGate()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString)")
        let store = PrefetchStore(root: dir)
        let pf = Prefetcher(token: "t", budget: 100_000_000, headers: [:], store: store,
                            urgentExclusiveSeconds: 30) { unit, _ in
            await gate.wait(key: unit.key)
            return Data(count: 1000)
        }
        let u = units(20)
        pf.setUnits(u)
        await waitUntil { gate.started.count == 3 }
        _ = pf.follow(u[5], urgent: true)
        gate.release(3)
        pf.storePartial(key: "k5", data: Data(count: 400_000), expected: 1_000_000)
        XCTAssertEqual(pf.partialSegment(key: "k5")?.data.count, 400_000)
        XCTAssertTrue(pf.hasPartialOrTail(key: "k5"))
        XCTAssertEqual(pf.progressSample().targetReceived, 400_000,
                       "partial bytes invisible to watchdog sample")
        XCTAssertNil(pf.follow(u[5], urgent: true),
                     "whole-segment feed opened beside a retained partial")
        pf.storeCompletedSegment(key: "k5", data: Data(count: 1_000_000), mime: "video/mp2t")
        XCTAssertNil(pf.partialSegment(key: "k5"))
        XCTAssertEqual(pf.cached("k5")?.count, 1_000_000)
        // Budget not cleared across relays/gate episodes.
        XCTAssertTrue(pf.claimTrickleCancel(for: "k6"))
        XCTAssertTrue(pf.claimTrickleCancel(for: "k6"))
        pf.endUrgentExclusive(for: "k5")
        _ = pf.follow(u[6], urgent: true)
        XCTAssertFalse(pf.claimTrickleCancel(for: "k6"),
                       "trickle budget reset across relays")
        XCTAssertEqual(pf.trickleCancelCount(for: "k6"), 2)
        pf.stop(); gate.release(100)
        try? FileManager.default.removeItem(at: dir)
    }

    /// E: dead-token codes and the per-position refresh budget.
    func testSegmentAuthFailureAndRefreshPolicy() {
        XCTAssertTrue(SegmentAuthFailure.isAuthCode(401))
        XCTAssertTrue(SegmentAuthFailure.isAuthCode(403))
        XCTAssertTrue(SegmentAuthFailure.isAuthCode(404))
        XCTAssertFalse(SegmentAuthFailure.isAuthCode(500))
        XCTAssertFalse(SegmentAuthFailure.isAuthCode(200))
        // Forced (dead token / stalled): refresh regardless of address age, twice per spot.
        XCTAssertTrue(AddressRefreshPolicy.shouldRefresh(
            force: true, refreshesAtPosition: 0, addressAge: 1, openedBeforeResolve: false))
        XCTAssertTrue(AddressRefreshPolicy.shouldRefresh(
            force: true, refreshesAtPosition: 1, addressAge: 1, openedBeforeResolve: false))
        XCTAssertFalse(AddressRefreshPolicy.shouldRefresh(
            force: true, refreshesAtPosition: 2, addressAge: 999, openedBeforeResolve: true),
            "same position must not refresh forever")
        // Ordinary path still needs an old address.
        XCTAssertFalse(AddressRefreshPolicy.shouldRefresh(
            force: false, refreshesAtPosition: 0, addressAge: 10, openedBeforeResolve: false))
        XCTAssertTrue(AddressRefreshPolicy.shouldRefresh(
            force: false, refreshesAtPosition: 0, addressAge: 61, openedBeforeResolve: false))
        XCTAssertEqual(AddressRefreshPolicy.positionBucket(95), 9)
        XCTAssertEqual(AddressRefreshPolicy.positionBucket(101), 10)
    }

    func testContentRangeStartParsing() {
        XCTAssertEqual(LocalHLSProxy.contentRangeStart("bytes 100-199/1000"), 100)
        XCTAssertEqual(LocalHLSProxy.contentRangeStart("bytes 0-99/*"), 0)
        XCTAssertNil(LocalHLSProxy.contentRangeStart(nil))
        XCTAssertNil(LocalHLSProxy.contentRangeStart("bytes */1000"))
    }

    /// Real network: Apple's public bipbop HLS through the loopback proxy, prefetch until the byte budget,
    /// then a seek re-targets the prefetch. Budget = TEST_RUNNER_STV_LIVE_PREFETCH_MB (default 40).
    func testLiveAppleHLSPrefetchReachesBudget() async throws {
        let mb = Int(ProcessInfo.processInfo.environment["STV_LIVE_PREFETCH_MB"] ?? "") ?? 40
        let master = "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_ts/master.m3u8"
        let proxy = LocalHLSProxy.shared
        guard let purl = proxy.playlistURL(master, headers: [:], strip: false, budget: mb * 1_048_576),
              let tok = LocalHLSProxy.token(of: purl) else { return XCTFail("proxy did not start") }
        defer { proxy.release(tok) }
        let m: Data
        do { (m, _) = try await URLSession.shared.data(from: URL(string: purl)!) } catch { throw XCTSkip("network unavailable: \(error)") }
        // Highest-bandwidth variant (the one AVPlayer would settle on with a fast link).
        let lines = String(decoding: m, as: UTF8.self).split(separator: "\n").map(String.init)
        var best: (bw: Int, url: String)?
        for (i, l) in lines.enumerated() where l.hasPrefix("#EXT-X-STREAM-INF") {
            let bw = Int(l.components(separatedBy: "BANDWIDTH=").last?.split(separator: ",").first ?? "") ?? 0
            if lines.indices.contains(i + 1), bw > (best?.bw ?? -1) { best = (bw, lines[i + 1]) }
        }
        let variant = try XCTUnwrap(best?.url)
        XCTAssertTrue(variant.hasPrefix("http://127.0.0.1"), "variant rewritten to proxy")
        let (media, _) = try await URLSession.shared.data(from: URL(string: variant)!)
        let segURLs = String(decoding: media, as: UTF8.self).split(separator: "\n").map(String.init).filter { $0.hasPrefix("http://127.0.0.1") }
        XCTAssertGreaterThan(segURLs.count, 10)
        let t0 = Date()
        proxy.setPosition(tok, 0)
        var st = proxy.status(tok)!
        let deadline = Date().addingTimeInterval(Double(mb) * 0.6 + 40)
        while st.bytes < mb * 1_048_576, Date() < deadline {
            try await Task.sleep(for: .milliseconds(500)); st = proxy.status(tok)!
        }
        let secs = Date().timeIntervalSince(t0)
        print("PREFETCH live: budget \(mb)MB → \(st.bytes / 1_048_576)MB ahead in \(String(format: "%.1f", secs))s, contiguous until \(Int(st.until))s")
        XCTAssertGreaterThanOrEqual(st.bytes, mb * 1_048_576, "prefetch did not reach the byte budget")
        // Not wildly over budget (concurrency 3 → at most a few segments over).
        XCTAssertLessThan(st.bytes, mb * 1_048_576 + 12 * 1_048_576)
        // The player's first segment request is now served from the disk cache, byte-identical to upstream.
        let (cached, _) = try await URLSession.shared.data(from: URL(string: segURLs[0])!)
        let upURL = URL(string: LocalHLSProxy.unb64(String(variant.split(separator: "=").last!))!)!
        let (upMedia, _) = try await URLSession.shared.data(from: upURL)
        let upstreamSeg = try XCTUnwrap(HLSMedia.parse(String(decoding: upMedia, as: UTF8.self), base: upURL)?.first)
        let (direct, _) = try await URLSession.shared.data(from: upstreamSeg.url)
        XCTAssertEqual(cached, direct)
        // Seek: prefetch restarts from the new position.
        proxy.setPosition(tok, 300)
        let d2 = Date().addingTimeInterval(60)
        repeat { try await Task.sleep(for: .milliseconds(500)); st = proxy.status(tok)! } while st.until < 330 && Date() < d2
        print("PREFETCH live: after seek to 300s → contiguous until \(Int(st.until))s, \(st.bytes / 1_048_576)MB ahead")
        XCTAssertGreaterThanOrEqual(st.until, 330)
    }

    /// AVPlayer really plays through the proxy (HLS and Range-served MP4), and MP4 prefetch fills chunks.
    func testLiveAVPlayerThroughProxyHLSAndMP4() async throws {
        let proxy = LocalHLSProxy.shared
        let hls = "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_ts/master.m3u8"
        let mp4 = "https://devstreaming-cdn.apple.com/videos/wwdc/2016/102w0bsn0ge83qfv7za/102/102_sd_platforms_state_of_the_union.mp4"
        for (kind, url) in [("hls", hls), ("mp4", mp4)] {
            let p = kind == "hls" ? proxy.playlistURL(url, headers: [:], strip: false, budget: 30 * 1_048_576)
                                  : proxy.mp4URL(url, headers: [:], budget: 30 * 1_048_576)
            let purl = try XCTUnwrap(p), tok = try XCTUnwrap(LocalHLSProxy.token(of: purl))
            defer { proxy.release(tok) }
            let player = await AVPlayer(url: URL(string: purl)!)
            await MainActor.run { player.isMuted = true; player.play() }
            let deadline = Date().addingTimeInterval(40)
            var t = 0.0
            while Date() < deadline {
                try await Task.sleep(for: .milliseconds(500))
                t = await MainActor.run { player.currentTime().seconds }
                proxy.setPosition(tok, kind == "mp4" ? 0 : t)
                if t > 3 { break }
                if await MainActor.run(body: { player.currentItem?.status == .failed }) { break }
            }
            let err = await MainActor.run { player.currentItem?.error?.localizedDescription }
            print("PREFETCH avplayer \(kind): played \(String(format: "%.1f", t))s err=\(err ?? "nil")")
            XCTAssertGreaterThan(t, 3, "\(kind) did not play through the proxy: \(err ?? "")")
            await MainActor.run { player.pause() }
            if kind == "mp4" {
                var st = proxy.status(tok)!
                let d = Date().addingTimeInterval(60)
                while st.bytes < 30 * 1_048_576, Date() < d { try await Task.sleep(for: .milliseconds(500)); st = proxy.status(tok)! }
                print("PREFETCH mp4: \(st.bytes / 1_048_576)MB cached, chunks \(proxy.mp4Chunks(tok))")
                XCTAssertGreaterThanOrEqual(st.bytes, 30 * 1_048_576)
                // A range crossing a chunk boundary is byte-identical to the origin.
                var r1 = URLRequest(url: URL(string: purl)!); r1.setValue("bytes=2097000-2097999", forHTTPHeaderField: "Range")
                var r2 = URLRequest(url: URL(string: url)!); r2.setValue("bytes=2097000-2097999", forHTTPHeaderField: "Range")
                let (a, ra) = try await URLSession.shared.data(for: r1)
                let (b, _) = try await URLSession.shared.data(for: r2)
                XCTAssertEqual((ra as? HTTPURLResponse)?.statusCode, 206)
                XCTAssertEqual(a.count, 1000); XCTAssertEqual(a, b)
            }
        }
    }
}

/// Argus 551 / Ladon vectors checked against hongguo-open-player 3f687c5 (argus.js); placeholder IDs only.
final class HGPlayerSigningTests: XCTestCase {
    func testArgus551AndLadonVector1() throws {
        let body = Array("".utf8)
        let h = try HGPlayerSign.playbackHeaders(query: "aid=1967&device_id=dev_aaaaaaaa&iid=111", body: body,
                                                timestamp: 1700000000, argusRandom: 659662259, ladonRandom: 67305985)
        XCTAssertEqual(h["x-argus"], "8oF304qEDbfv2tmuZJhSIR1pFbZa9D3QxvEEiVNrm54Av877F40mKNw0TvKKIWEIod2TkiLHixpM/c7R/aH6SN4vNA1rmBvt6FoGwDuVmfhMF9iiybRqoTUi2RbP8uE5ALD4Ab7uj/YzTRotQ6Pcg5DHng6zlrLi8umMY06+ej6UDAUZ5SJhbxRwtrH6xnwiVN2oHb48o0UuVo+5NzLAfo7m0RTVrlv1tqexZboMHKNDJ39b8HlSahjZyJ5/ETs3dVZeoQ3MPF7vQE6qDjGksCd8")
        XCTAssertEqual(h["x-ladon"], "AQIDBKM7Y7bWnOIUXmTybD6/MpGbuge4sBwUJsyHVivhtMsH")
        XCTAssertNil(h["x-gorgon"])
        XCTAssertNil(h["x-medusa"])
        XCTAssertNil(h["x-ss-stub"])
    }
    func testArgus551AndLadonVector2() throws {
        let body = Array("{\"video_id\":\"7683440834066271256\"}".utf8)
        let h = try HGPlayerSign.playbackHeaders(query: "aid=8662&device_id=test_device_0001&iid=test_iid_0001&version_name=7.3.9.32", body: body,
                                                timestamp: 1794360000, argusRandom: 4294967295, ladonRandom: 67305985)
        XCTAssertEqual(h["x-argus"], "8oGtly/q30zomF9jsMsfO3JH1WF7TLiPqtHvN1FuiHsrhW6sN8z+qJZZcPfczvamyDR/2qTQGr/N7GbvAj6ucmVkkmjscfFAAp2gUTcO2/wuJyg477IghAlTRVtzoWlteCii1qzMo0/1RokgXn7YLtNR2hpv5SQGpAMAy4Bb+yHqSJ8tEo+UhB08tF95IzZJPwmSbmzlawaLXKcMO+PyUmBFKRdh2GyZKD8stvwz9vcQ9wpd0Fkj+AL+mETq3iqxishDUAnU6vg/OCwEPYt/FcaopRmsXY6WoBjTwwbKu4jAmQ==")
        XCTAssertEqual(h["x-ladon"], "AQIDBN3Xttm3qfFgkTVv7tBrb9bF8APHUjBLe2ja98bNrRn+")
        XCTAssertNil(h["x-gorgon"])
        XCTAssertNil(h["x-medusa"])
        XCTAssertEqual(h["x-ss-stub"], "3B5CDED53D6FBAB1380ADF920399605E")
    }
}
