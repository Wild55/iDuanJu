import Network
import XCTest
@testable import STV

/// What sources may send to the player: odd numbers, byte ranges, upstream errors, addresses of the local network.
final class PlaybackInputTests: XCTestCase {
    private var upstreamProxy = LocalHLSProxy()

    /// Real HTTP upstream with Range/206.
    private func upstream(_ data: Data) throws -> String {
        let id = Int32.random(in: 100_000...9_000_000)
        return try XCTUnwrap(upstreamProxy.tdURL(TDFileRef(id: id), budget: 0, source: MockTDFileSource(data, block: 65_536), chunk: 262_144))
    }

    private func get(_ address: String, _ range: String? = nil) async throws -> (HTTPURLResponse, Data) {
        var r = URLRequest(url: try XCTUnwrap(URL(string: address)))
        r.timeoutInterval = 30
        if let range { r.setValue(range, forHTTPHeaderField: "Range") }
        let (d, resp) = try await URLSession(configuration: .ephemeral).data(for: r)
        return (try XCTUnwrap(resp as? HTTPURLResponse), d)
    }

    func testMalformedPlaylistNumbers() throws {
        let text = """
        #EXTM3U
        #EXT-X-BYTERANGE:
        #EXTINF:inf,
        a.ts
        #EXT-X-BYTERANGE:9223372036854775807@9223372036854775807
        #EXTINF:nan,
        b.ts
        #EXT-X-BYTERANGE:-5@3
        #EXTINF:6,
        c.ts
        #EXT-X-BYTERANGE:100@50
        #EXTINF:6,
        d.ts
        #EXT-X-BYTERANGE:10
        #EXTINF:6,
        d.ts
        """
        let units = try XCTUnwrap(HLSMedia.parse(text, base: URL(string: "https://h.example/x.m3u8")!))
        XCTAssertEqual(units.map(\.range), [nil, nil, nil, 50...149, 150...159])
        XCTAssertEqual(units.map(\.start), [0, 0, 0, 6, 12])
        // lengths nobody can have made count for nothing
        func segs(_ prefix: String, _ n: Int, _ duration: String) -> [String] { (0..<n).flatMap { ["#EXTINF:\(duration),", "\(prefix)\($0).ts"] } }
        var ads = ["#EXTM3U", "#EXT-X-TARGETDURATION:10"]
        ads += segs("main", 6, "6")
        ads.append("#EXT-X-DISCONTINUITY")
        ads += segs("https://bfzy.example/video/adjump/time/ad", 3, "1e300")
        ads.append("#EXT-X-DISCONTINUITY")
        ads += segs("main9", 6, "6")
        ads.append("#EXT-X-ENDLIST")
        XCTAssertEqual(HLSAdFilter.filter(ads.joined(separator: "\n"), base: URL(string: "https://v.example.com/a/index.m3u8")!).removed, 3)
    }

    func testDanmakuColoursOutOfRange() {
        let rows = DanmakuFile.parse(Data(##"{"danmuku":[[1,0,1e30,"x","甲"],[2,0,16711680,"x","乙"],[3,0,"#00FF00","x","丙"],[4,0,-1e30,"x","丁"]]}"##.utf8))
        XCTAssertEqual(rows.map(\.text), ["甲", "乙", "丙", "丁"])
        XCTAssertEqual(rows.map(\.color), ["#FFFFFF", "#FF0000", "#00FF00", "#FFFFFF"])
        XCTAssertEqual(DanmakuFile.parse(Data(#"[{"time":1,"text":"a","color":1e300},{"time":2,"text":"b","color":255}]"#.utf8)).map(\.color), ["#FFFFFF", "#0000FF"])
    }

    func testDanmakuOnlyComesFromTheWeb() async {
        let f = await DanmakuFile.fetch("file:///etc/hosts")
        XCTAssertEqual(f.error, "弹幕地址无效")
        let lan = await DanmakuFile.fetch("http://192.168.1.1/d.xml", lan: false)
        XCTAssertEqual(lan.error, LanPolicy.message)
    }

    func testHeaderFieldsKeepTheirCommas() {
        XCTAssertEqual(MPVPlayerEngine.headerFields(["Cookie": "a=1, b=2", "X": "y", "Referer": "r", "User-Agent": "u"]), "Cookie: a=1\\, b=2,X: y")
        XCTAssertEqual(MPVPlayerEngine.headerFields([:]), "")
    }

    func testEndsThatComeTooEarly() {
        XCTAssertTrue(PlaybackCoordinator.endsEarly(at: 100, of: 3000))
        XCTAssertFalse(PlaybackCoordinator.endsEarly(at: 2950, of: 3000))
        XCTAssertFalse(PlaybackCoordinator.endsEarly(at: 5, of: 12))
        XCTAssertFalse(PlaybackCoordinator.endsEarly(at: 0, of: 0))
        XCTAssertFalse(PlaybackCoordinator.endsEarly(at: .nan, of: 3000))
    }

    func testSlicesOfABiggerFilePassThrough() async throws {
        XCTAssertEqual(LocalHLSProxy.slice("bytes=0-99"), LocalHLSProxy.Slice(from: 0, to: 99))
        XCTAssertEqual(LocalHLSProxy.slice("Bytes=100-"), LocalHLSProxy.Slice(from: 100, to: nil))
        for whole in [nil, "bytes=0-", "bytes=-5", "bytes=5-2", "bytes=0-1,5-6", "bytes=0-9223372036854775807", "items=0-1", "bytes=a-b"] { XCTAssertNil(LocalHLSProxy.slice(whole), whole ?? "nil") }

        let data = Data((0..<(2 * 1_048_576 + 33)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
        let up = try upstream(data), proxy = LocalHLSProxy()
        let list = try XCTUnwrap(proxy.playlistURL(up, headers: [:], strip: false))
        for kind in ["s.ts", "r"] {
            let address = list.replacingOccurrences(of: "/p.m3u8?", with: "/\(kind)?")
            let (h, d) = try await get(address, "bytes=1000-1099")
            XCTAssertEqual(h.statusCode, 206, kind)
            XCTAssertEqual(h.value(forHTTPHeaderField: "Content-Range"), "bytes 1000-1099/\(data.count)", kind)
            XCTAssertEqual(h.value(forHTTPHeaderField: "Content-Length"), "100", kind)
            XCTAssertEqual(d, data.subdata(in: 1000..<1100), kind)
            let (_, all) = try await get(address, "bytes=0-")
            XCTAssertEqual(all, data, kind)
            let (h3, tail) = try await get(address, "bytes=\(data.count - 10)-")
            XCTAssertEqual(h3.statusCode, 206, kind)
            XCTAssertEqual(tail, data.suffix(10), kind)
        }
    }

    func testUpstreamErrorsAndForbiddenAddresses() async throws {
        let up = try upstream(Data("#EXTM3U\n".utf8)), proxy = LocalHLSProxy()
        let gone = String(up[..<(try XCTUnwrap(up.range(of: "/tg/"))).upperBound]) + "1.mp4"
        for kind in ["p.m3u8", "s.ts", "r"] {
            let address = try XCTUnwrap(proxy.playlistURL(gone, headers: [:], strip: false)).replacingOccurrences(of: "/p.m3u8?", with: "/\(kind)?")
            let (h, _) = try await get(address)
            XCTAssertEqual(h.statusCode, 404, kind)
        }
        let dead = try XCTUnwrap(proxy.playlistURL("http://127.0.0.1:9/x.m3u8", headers: [:], strip: false))
        let (h, _) = try await get(dead)
        XCTAssertEqual(h.statusCode, 502)
        // a TVBox source may not reach another server of this device
        let own = try XCTUnwrap(proxy.playlistURL(up, headers: [:], strip: false, lan: true))
        let (h2, d2) = try await get(own)
        XCTAssertEqual(h2.statusCode, 403)
        XCTAssertEqual(String(decoding: d2, as: UTF8.self), LanPolicy.device)
        XCTAssertEqual(LocalHLSProxy.status(URLError(.timedOut)), 502)
        XCTAssertEqual(LocalHLSProxy.status(SegmentFeed.Status(code: 302)), 403)
        XCTAssertEqual(LocalHLSProxy.status(SegmentFeed.Status(code: 410)), 410)
    }

    func testFetchesAreBounded() async throws {
        let up = try upstream(Data(count: 300_000))
        let ok = try await SegmentFeed.fetch(URLRequest(url: URL(string: up)!), limit: 400_000)
        XCTAssertEqual(ok.data.count, 300_000)
        do { _ = try await SegmentFeed.fetch(URLRequest(url: URL(string: up)!), limit: 100_000); XCTFail("no limit") } catch { XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum) }
    }

    func testPrefetcherFollowDoesNotReuseFailedFeed() async throws {
        let deadURL = URL(string: "http://127.0.0.1:9/seg0.ts")!
        let unit = PrefetchUnit(key: "dead-seg0", url: deadURL, range: nil, start: 0, duration: 3)
        let pf = Prefetcher(token: "t-fail", budget: 1_048_576, headers: [:], open: { u, _ in
            SegmentFeed(session: .shared, request: URLRequest(url: u.url))
        }, fetch: { _, _ in Data() })
        defer { pf.stop() }
        let first = try XCTUnwrap(pf.follow(unit))
        do { _ = try await first.head(); XCTFail("dead port should fail") } catch {}
        XCTAssertTrue(first.hasFailed)
        pf.dropFeed(for: unit.key, first)
        let second = try XCTUnwrap(pf.follow(unit))
        XCTAssertFalse(first === second, "retry must open a fresh SegmentFeed instead of returning the failed one")
    }

    func testControlResourceKeyIsCachedInMemoryAfterFirstFetch() async throws {
        let keyBytes = Data((0..<16).map { UInt8($0 + 1) })
        let up = try upstream(keyBytes), proxy = LocalHLSProxy()
        let keyProxyURL = try XCTUnwrap(proxy.playlistURL(up, headers: [:], strip: false))
            .replacingOccurrences(of: "/p.m3u8?", with: "/r?")
        let (h1, d1) = try await get(keyProxyURL)
        XCTAssertEqual(h1.statusCode, 200)
        XCTAssertEqual(d1, keyBytes)
        // Release upstream server route; second fetch of /r must still succeed from LocalHLSProxy's RAM cache.
        if let upTok = LocalHLSProxy.token(of: up) { upstreamProxy.release(upTok) }
        let (h2, d2) = try await get(keyProxyURL)
        XCTAssertEqual(h2.statusCode, 200)
        XCTAssertEqual(d2, keyBytes)
    }

    func testProxyRejectsNonM3U8PlaylistPayloadWith502() async throws {
        let html = Data("<html><body>Access Denied</body></html>".utf8)
        let up = try upstream(html), proxy = LocalHLSProxy()
        let pl = try XCTUnwrap(proxy.playlistURL(up, headers: [:], strip: false))
        let (h, _) = try await get(pl)
        XCTAssertEqual(h.statusCode, 502)
        XCTAssertFalse(LocalHLSProxy.isValidPlaylist("<html>nope</html>"))
        XCTAssertTrue(LocalHLSProxy.isValidPlaylist("\u{FEFF}  #EXTM3U\n#EXTINF:4,\nseg.ts"))
    }

    func testProxyRecoversAfterListenerDroppedAndRebindsSamePort() async throws {
        let m3u8 = Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg.ts\n#EXT-X-ENDLIST\n".utf8)
        let up = try upstream(m3u8), proxy = LocalHLSProxy()
        let pl = try XCTUnwrap(proxy.playlistURL(up, headers: [:], strip: false))
        let url = try XCTUnwrap(URL(string: pl))
        let originalPort = proxy.boundPort
        XCTAssertGreaterThan(originalPort, 0)
        XCTAssertTrue(proxy.isLiveProxyURL(url))

        proxy.debugDropListenerForTesting()
        XCTAssertFalse(proxy.isLiveProxyURL(url))

        let rebound = proxy.ensureListening()
        XCTAssertEqual(Int(rebound ?? 0), originalPort)
        XCTAssertTrue(proxy.isLiveProxyURL(url))

        let (h, body) = try await get(pl)
        XCTAssertEqual(h.statusCode, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).hasPrefix("#EXTM3U"))
    }

    func testConcurrentStartSharesSingleLivePort() async throws {
        let m3u8 = Data("#EXTM3U\n#EXTINF:4,\na.ts\n#EXT-X-ENDLIST\n".utf8)
        let up = try upstream(m3u8), proxy = LocalHLSProxy()
        let urls = await withTaskGroup(of: String?.self) { group in
            for _ in 0..<8 {
                group.addTask { proxy.playlistURL(up, headers: [:], strip: false) }
            }
            var out: [String] = []
            for await u in group { if let u { out.append(u) } }
            return out
        }
        XCTAssertEqual(urls.count, 8)
        let ports = Set(urls.compactMap { URL(string: $0)?.port })
        XCTAssertEqual(ports.count, 1)
        for u in urls {
            let (h, _) = try await get(u)
            XCTAssertEqual(h.statusCode, 200)
        }
    }

    func testDisguisedImageSegmentHeaderIsStrippedEvenWhenStripFlagIsFalse() {
        var fakeJpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])
        var ts = Data(count: 188 * 6)
        for i in 0..<6 { ts[i * 188] = 0x47 }
        fakeJpeg.append(ts)
        let out = LocalHLSProxy.normalizeSegment(fakeJpeg, strip: false)
        XCTAssertEqual(out.first, 0x47)
        XCTAssertEqual(out.count, ts.count)
    }

    func testPlaylistRewritePreservesDataKeyURIAndHandlesHead() async throws {
        let m3u8 = Data("""
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAAAAAA=="
        #EXTINF:6,
        seg0.ts
        #EXT-X-ENDLIST
        """.utf8)
        let up = try upstream(m3u8), proxy = LocalHLSProxy()
        let pl = try XCTUnwrap(proxy.playlistURL(up, headers: [:], strip: false))
        let (h, body) = try await get(pl)
        XCTAssertEqual(h.statusCode, 200)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains(#"URI="data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAAAAAA==""#))

        var headReq = URLRequest(url: try XCTUnwrap(URL(string: pl)))
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await URLSession(configuration: .ephemeral).data(for: headReq)
        XCTAssertEqual((headResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(headData.isEmpty)
    }

    func testPlaylistRewriteMaterializesLongDataSubPlaylistsAndRoutesSubtitlesAsResources() async throws {
        XCTAssertNil(LocalHLSProxy.decodeDataPlaylist("data:text/plain,not-a-playlist"))
        XCTAssertEqual(
            LocalHLSProxy.decodeDataPlaylist("data:application/vnd.apple.mpegurl,#EXTM3U%0A#EXTINF:4,%0Aseg.ts%0A#EXT-X-ENDLIST"),
            "#EXTM3U\n#EXTINF:4,\nseg.ts\n#EXT-X-ENDLIST"
        )

        let vttBody = Data("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\n你好\n".utf8)
        let vttUpstream = try upstream(vttBody)
        let subPlaylist = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n\(vttUpstream)\n#EXT-X-ENDLIST\n"
        let subDataURI = "data:application/vnd.apple.mpegurl;base64," + Data(subPlaylist.utf8).base64EncodedString()

        let segUpstream = try upstream(Data([0x47, 0x00, 0x00, 0x10]))
        let variantLines = (0..<80).map { idx in
            "#EXTINF:10.0,\n\(segUpstream)?token=\(String(repeating: "t", count: 40))&\(idx)"
        }
        let longVariant = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n" + variantLines.joined(separator: "\n") + "\n#EXT-X-ENDLIST\n"
        let varDataURI = "data:application/vnd.apple.mpegurl;base64," + Data(longVariant.utf8).base64EncodedString()
        XCTAssertGreaterThan(varDataURI.count, 4096)

        let master = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="繁體中文",DEFAULT=YES,LANGUAGE="zh-Hant",URI="\(subDataURI)"
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,RESOLUTION=1920x1080,SUBTITLES="subs"
        \(varDataURI)
        """
        let proxy = LocalHLSProxy()
        let rootURL = try XCTUnwrap(proxy.playlistURL("https://cdn.example.com/master.m3u8", headers: [:], strip: false, budget: 4 * 1_048_576, inlineManifest: master))
        let token = try XCTUnwrap(LocalHLSProxy.token(of: rootURL))
        defer { proxy.release(token) }

        let (hMaster, dMaster) = try await get(rootURL)
        XCTAssertEqual(hMaster.statusCode, 200)
        let rewrittenMaster = String(decoding: dMaster, as: UTF8.self)
        XCTAssertFalse(rewrittenMaster.contains("data:application/vnd.apple.mpegurl"))

        let lines = rewrittenMaster.split(separator: "\n").map(String.init)
        let subLine = try XCTUnwrap(lines.first { $0.hasPrefix("#EXT-X-MEDIA:") })
        let subRange = try XCTUnwrap(subLine.range(of: #"http://127\.0\.0\.1:\d+/[^"]+"#, options: .regularExpression))
        let proxiedSubURL = String(subLine[subRange])
        let proxiedVarURL = try XCTUnwrap(lines.last { $0.hasPrefix("http://127.0.0.1:") })
        XCTAssertLessThan(proxiedVarURL.count, 256)

        let (hVar, dVar) = try await get(proxiedVarURL)
        XCTAssertEqual(hVar.statusCode, 200)
        let rewrittenVar = String(decoding: dVar, as: UTF8.self)
        let segLines = rewrittenVar.split(separator: "\n").filter { $0.hasPrefix("http://127.0.0.1:") && $0.contains("/s.ts?") }
        XCTAssertEqual(segLines.count, 80)

        let (hSub, dSub) = try await get(proxiedSubURL)
        XCTAssertEqual(hSub.statusCode, 200)
        let rewrittenSub = String(decoding: dSub, as: UTF8.self)
        let vttProxiedURL = try XCTUnwrap(rewrittenSub.split(separator: "\n").map(String.init).first { $0.contains("/r?") })
        XCTAssertFalse(rewrittenSub.contains("/s.ts?"))

        let (hVtt, dVtt) = try await get(vttProxiedURL)
        XCTAssertEqual(hVtt.statusCode, 200)
        XCTAssertEqual(dVtt, vttBody)
    }

    private func startHoldingServer(matching pathSubstring: String? = nil, onRequest: @escaping @Sendable () -> Void, onClosed: @escaping @Sendable () -> Void) throws -> (NWListener, UInt16) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let q = DispatchQueue(label: "test.holding.server")
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: q)
            let state = NSLock()
            var buf = Data()
            var matched = pathSubstring == nil
            var notified = false
            func drain() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, err in
                    var fireReq = false
                    var fireClose = false
                    state.withLock {
                        if let data, !data.isEmpty {
                            buf.append(data)
                            if !matched, let sub = pathSubstring,
                               String(decoding: buf, as: UTF8.self).contains(sub) {
                                matched = true
                            }
                            if matched, !notified {
                                notified = true
                                fireReq = true
                            }
                        }
                        if done || err != nil {
                            if matched { fireClose = true }
                        }
                    }
                    if fireReq { onRequest() }
                    if fireClose { onClosed() }
                    if done || err != nil {
                        conn.cancel()
                    } else {
                        drain()
                    }
                }
            }
            drain()
        }
        listener.start(queue: q)
        _ = ready.wait(timeout: .now() + 2)
        let port = try XCTUnwrap(listener.port?.rawValue)
        return (listener, port)
    }

    func testSegmentFeedReaderCancellationWakesImmediately() async throws {
        let reqSeen = XCTestExpectation(description: "upstream received request")
        reqSeen.assertForOverFulfill = false
        let (listener, port) = try startHoldingServer(onRequest: { reqSeen.fulfill() }, onClosed: {})
        defer { listener.cancel() }

        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/seg.ts"))
        let feed = SegmentFeed(session: URLSession(configuration: .ephemeral), request: URLRequest(url: url))
        defer { feed.cancel() }

        await fulfillment(of: [reqSeen], timeout: 2.0)

        let reader = Task { try await feed.head() }
        try await Task.sleep(nanoseconds: 50_000_000)
        let t0 = Date()
        reader.cancel()
        do {
            _ = try await reader.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
        }
    }

    func testRelayCancelsUpstreamFeedWhenClientDisconnects() async throws {
        for budget in [0, 4 * 1_048_576] {
            let reqSeen = XCTestExpectation(description: "upstream received segment GET (budget=\(budget))")
            reqSeen.assertForOverFulfill = false
            let closed = XCTestExpectation(description: "upstream connection closed on client abort (budget=\(budget))")
            closed.assertForOverFulfill = false
            let (listener, port) = try startHoldingServer(
                matching: "/seg_seek.ts",
                onRequest: { reqSeen.fulfill() },
                onClosed: { closed.fulfill() }
            )
            defer { listener.cancel() }

            let manifest = """
            #EXTM3U
            #EXT-X-TARGETDURATION:10
            #EXTINF:10,
            http://127.0.0.1:\(port)/seg_0.ts
            #EXTINF:10,
            http://127.0.0.1:\(port)/seg_1.ts
            #EXTINF:10,
            http://127.0.0.1:\(port)/seg_2.ts
            #EXTINF:10,
            http://127.0.0.1:\(port)/seg_seek.ts
            #EXT-X-ENDLIST
            """
            let proxy = LocalHLSProxy()
            let plURL = try XCTUnwrap(proxy.playlistURL(
                "https://cdn.example.com/live.m3u8",
                headers: [:],
                strip: false,
                budget: budget,
                inlineManifest: manifest
            ))
            let token = try XCTUnwrap(LocalHLSProxy.token(of: plURL))
            defer { proxy.release(token) }

            let (_, plBody) = try await get(plURL)
            let rewritten = String(decoding: plBody, as: UTF8.self)
            let segLines = rewritten.split(separator: "\n").map(String.init).filter { $0.contains("/s.ts?") }
            let proxiedSeg = try XCTUnwrap(segLines.last)
            let proxiedURL = try XCTUnwrap(URL(string: proxiedSeg))
            let proxyPort = try XCTUnwrap(proxiedURL.port.flatMap { UInt16(exactly: $0) }.flatMap { NWEndpoint.Port(rawValue: $0) })
            let pathAndQuery = proxiedURL.path + (proxiedURL.query.map { "?\($0)" } ?? "")

            let client = NWConnection(host: "127.0.0.1", port: proxyPort, using: .tcp)
            let clientReady = DispatchSemaphore(value: 0)
            client.stateUpdateHandler = { state in
                if case .ready = state { clientReady.signal() }
            }
            client.start(queue: DispatchQueue(label: "test.relay.client"))
            XCTAssertEqual(clientReady.wait(timeout: .now() + 2), .success)

            let rawGET = "GET \(pathAndQuery) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
            client.send(content: Data(rawGET.utf8), completion: .contentProcessed { _ in })

            await fulfillment(of: [reqSeen], timeout: 2.0)
            client.forceCancel()

            await fulfillment(of: [closed], timeout: 2.0)
        }
    }

    func testPrefetcherBackwardSeekCancelsStaleInFlightAndRefillsNewWindow() async throws {
        let store = PrefetchStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("stv-pf-\(UUID().uuidString)", isDirectory: true))
        defer { store.clearAll() }

        let lock = NSLock()
        var started: [Int] = []
        var cancelled: Set<Int> = []
        let staleStarted = XCTestExpectation(description: "stale units 5 and 6 started")
        let staleCancelled = XCTestExpectation(description: "stale units 5 and 6 cancelled on backward seek")
        let newWindowStarted = XCTestExpectation(description: "new window unit 1 started after backward seek")
        newWindowStarted.assertForOverFulfill = false

        let units = (0..<10).map { i in
            PrefetchUnit(key: "u-\(i)", url: URL(string: "https://cdn.example.com/\(i).ts")!, range: nil, start: Double(i * 10), duration: 10)
        }
        let pf = Prefetcher(token: "seek-back", budget: 20_000_000, headers: [:], store: store) { unit, _ in
            let idx = Int(unit.key.dropFirst(2)) ?? -1
            lock.withLock {
                started.append(idx)
                if started.filter({ $0 == 5 || $0 == 6 }).count == 2 { staleStarted.fulfill() }
                if idx == 1 { newWindowStarted.fulfill() }
            }
            if idx == 5 || idx == 6 {
                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                    return Data(count: 1024)
                } onCancel: {
                    lock.withLock {
                        cancelled.insert(idx)
                        if cancelled.isSuperset(of: [5, 6]) { staleCancelled.fulfill() }
                    }
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
            return Data(count: 1024)
        }
        defer { pf.stop() }

        pf.setPosition(50)
        pf.setUnits(units)
        await fulfillment(of: [staleStarted], timeout: 2.0)

        pf.setPosition(10)
        await fulfillment(of: [staleCancelled, newWindowStarted], timeout: 2.0)
    }
}
