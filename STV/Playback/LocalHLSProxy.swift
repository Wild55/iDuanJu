import Foundation
import Network
import UIKit
import zlib

/// Tiny loopback HTTP server (127.0.0.1, random port) for SupJav-style HLS:
/// - playlists are fetched with the embed's Referer/Origin and every URI is rewritten back to us;
/// - TS segments disguised as images (fake PNG/JPEG header in front of the MPEG-TS) get the header stripped;
/// - keys / init maps pass through unchanged.
/// Port of UAV-Downloader `sites/supjav.py::_strip_fake_header` + its HLS fetch path (Apache-2.0).
/// Only listens on loopback; nothing is reachable from the LAN.
///
/// Also the byte-budget pre-buffer for long-video sources: segments (`s.ts`) and MP4 ranges (`v.mp4`) are
/// served from `PrefetchStore` first; a per-token `Prefetcher` fills it ahead of the playhead.
final class LocalHLSProxy: @unchecked Sendable {
    /// Fresh resolve of the same stream (1.0.66 transparent token
    /// refresh): new headers / inline manifest / key, applied to the
    /// EXISTING route in place so the AVPlayer item, its variant URL
    /// alias and the PiP window never change.
    struct RefreshedRoute {
        var headers: [String: String]
        var inlineManifest: String?
        var rootUpstream: String
        var hlsKey: Data?
    }
    struct Route {
        var headers: [String: String]
        /// Legado-only opt-in: reuse plugin transport's redirect/domain/private-address policy; never the shared cookie jar.
        var guardedNet: PluginNet? = nil
        var contentType: String? = nil
        /// SupJav disguises TS as images; other sites must not be touched (fMP4 etc.).
        var strip: Bool
        var prefetcher: Prefetcher?
        /// MP4: total length once known.
        var length: Int?
        /// TDLib video streamed while it downloads (`/tg/<file id>`).
        var td: TDStreamSession?
        /// 红果 CENC MP4: content key, and the per-range decryptor once the header is read (`prepareCENC`).
        var cencKey: String?
        var cenc: CENCDecryptor.RangePlan?
        /// Pre-resolved HLS AES-128 key (16 bytes), served at `/<token>/k.key` when present.
        var hlsKey: Data? = nil
        /// In-memory cache for small control resources (AES-128 key / init map) so AVPlayer never stalls on re-reads.
        var resources: [String: (mime: String, data: Data)] = [:]
        /// In-flight control resource fetches (deduplicates proactive key warm-up and AVPlayer's immediate /r request).
        var inFlightResources: [String: Task<(mime: String, data: Data)?, Never>] = [:]
        /// Optional inline pre-resolved HLS playlist text for the root upstream URL.
        var inlineManifest: String? = nil
        var rootUpstream: String? = nil
        /// Materialized `data:` sub-playlists referenced inside a master/inline manifest, keyed by short ID.
        var inlineSubPlaylists: [String: InlineSubPlaylist] = [:]
        /// Set automatically when upstream playlist/segments use PNG `roUd` wrapping.
        var unwrapPNG: Bool = false
        /// MP4 chunk size (CENC uses small chunks so the header and first frames arrive fast on slow links).
        var chunk = BufferSettings.mp4Chunk
        /// TVBox: address policy of the playlist and of everything it names (see `LanPolicy`).
        var lan: Bool? = nil
        /// Bypass system proxy for upstream fetches (declared by plugins with `permissions.proxy: "direct"`).
        var direct: Bool = false
        /// Insertion order for bounded FIFO eviction (never wipes active routes wholesale).
        var seq: UInt64 = 0
        /// Last upstream segment 401/403/404 on this route: the baked-in token is dead and
        /// only a fresh resolve can fix it. The coordinator reads this on stall/failure —
        /// the player error for a proxied segment rarely carries the upstream code.
        var lastSegmentAuthFailure: (code: Int, at: Date)? = nil
        /// Range-parallel learning (1.0.52b), per upstream host on this
        /// route: hosts that answered 206, hosts whose token was reused
        /// successfully (second request / different segment), hosts where
        /// a parallel slice was refused (403/429/200) and must not retry.
        var range206Hosts: Set<String> = []
        var rangeReusableHosts: Set<String> = []
        var rangeDisabledHosts: Set<String> = []
        var successPathsByHost: [String: Set<String>] = [:]
        /// External subtitles to synthesize as HLS legible renditions for
        /// AVPlayer (1.0.57 PiP subtitles): host-drawn subtitles cannot
        /// enter the PiP window, and routes like Javrate (media playlist +
        /// top-level subtitles) / GetAV menu mode have no embedded
        /// rendition for AVPlayer to render there. Set only on the
        /// AVPlayer path; MPV keeps the plain playlist route untouched.
        var pipSubtitles: [HGSubtitle] = []
        /// Normalized WebVTT per pipSubtitles index, fetched once.
        var pipSubtitleData: [Int: Data] = [:]
        /// Root playlist text fetched while inspecting it for the
        /// synthetic master, reused by the variant request right after
        /// (short TTL) so synthesis does not double-fetch the playlist.
        var rootPlaylistCache: (upstream: String, data: Data, base: URL, at: Date)? = nil
        /// Coordinator-injected re-resolve for transparent token
        /// refresh (1.0.66); nil keeps the old fail-fast behaviour.
        var refreshHandler: (@Sendable () async throws -> RefreshedRoute)? = nil
        var refreshTask: Task<Bool, Never>? = nil
        var lastRefreshAt: Date? = nil
        var refreshWindowStart: Date? = nil
        var refreshCount = 0
        var lastRefreshOKAt: Date? = nil
        /// Segment key (host+path, token dropped) -> fresh URL after
        /// a refresh, for relays whose request carries the old URL.
        var refreshedSegmentURLs: [String: URL] = [:]
    }
    struct InlineSubPlaylist {
        let text: String
        let base: URL
        let isSubtitle: Bool
        /// Audio/subtitle/I-frame rendition playlist: never replaces video prefetch units,
        /// and its segments are tagged `rend=1` so they never steal the urgent gate.
        var isRendition: Bool = false
    }
    static let shared = LocalHLSProxy()

    private let queue = DispatchQueue(label: "stv.hlsproxy")
    private let probeQueue = DispatchQueue(label: "stv.hlsproxy.probe")
    /// Serialises listener start / restart / health-check so concurrent callers never race and drop a bound port.
    private let startGate = NSLock()
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var preferredPort: UInt16 = 0
    private var wanted = false
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var nextSeq: UInt64 = 0
    /// token → route (one token per resolved stream).
    private var routes: [String: Route] = [:]
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20
        // Explicit (1.0.45): target + chain + tail-resume + rendition must
        // not queue behind each other on one host.
        c.httpMaximumConnectionsPerHost = 6
        c.httpCookieStorage = .shared
        return URLSession(configuration: c)
    }()
    private let directSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.httpMaximumConnectionsPerHost = 6
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "HTTPProxy": "", "HTTPSProxy": "", "SOCKSProxy": "",
        ]
        return URLSession(configuration: c)
    }()
    /// Dedicated high-priority session for tiny control requests (m3u8 playlists & AES-128 keys),
    /// isolated from bulk `.ts` prefetch traffic so keys never stall with CoreMedia -16833.
    private let controlSession: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 15
        c.httpMaximumConnectionsPerHost = 6
        c.httpCookieStorage = .shared
        return URLSession(configuration: c)
    }()
    private let directControlSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.httpMaximumConnectionsPerHost = 6
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "HTTPProxy": "", "HTTPSProxy": "", "SOCKSProxy": "",
        ]
        return URLSession(configuration: c)
    }()

    private func upstreamSession(direct: Bool) -> URLSession { direct ? directSession : session }
    private func upstreamControlSession(direct: Bool) -> URLSession { direct ? directControlSession : controlSession }

    /// Restricted source media route. Other existing playback routes keep their previous behavior.
    /// Every manifest/key/segment/range/redirect is constrained to the resolved media host and public DNS.
    func legadoURL(_ media:LegadoMedia)throws->String {
        guard !media.headers.keys.contains(where:{["cookie","authorization"].contains($0.lowercased())}) else {
            throw LegadoError.rule("此媒体需要登录凭证；当前安全播放不转发账户 Cookie/Authorization")
        }
        let url=try LegadoMedia.checkedURL(media.url.absoluteString)
        let policy=DomainPolicy([url.host!])
        let net=PluginNet(pluginID:"legado-media-"+UUID().uuidString,jar:PluginCookieJar(file:nil),policy:{policy},log:{_ in})
        let ext=url.pathExtension.lowercased()
        let kind=ext=="m3u8" ? "p.m3u8" : "v."+(["mp3","m4a","aac","mp4"].contains(ext) ? ext : "bin")
        guard let local=register(url.absoluteString,headers:media.headers,strip:false,budget:0,kind:kind,strongToken:true),let token=Self.token(of:local) else{throw LegadoError.network("无法启动本机安全播放代理")}
        lock.lock();routes[token]?.guardedNet=net;lock.unlock()
        return local
    }
    private func data(for req:URLRequest,route:Route)async throws->(Data,URLResponse){
        guard let net=route.guardedNet else{return try await upstreamSession(direct: route.direct).data(for:req)}
        if let url=req.url{_ = try LegadoMedia.checkedURL(url.absoluteString)}
        return try await Task.detached(priority:.userInitiated){
            let r=try net.perform(req, direct: route.direct)
            guard let response=HTTPURLResponse(url:r.url,statusCode:r.status,httpVersion:nil,headerFields:r.headers) else{throw URLError(.badServerResponse)}
            return(r.body,response as URLResponse)
        }.value
    }

    /// Proxy URL for an upstream m3u8 (nil if the listener can't start).
    /// When `hlsKey` (16-byte AES-128 key) is supplied, `#EXT-X-KEY` URIs are rewritten to `/<token>/k.key`.
    func playlistURL(_ upstream: String, headers: [String: String], strip: Bool = true, budget: Int = 0, hlsKey: Data? = nil, lan: Bool? = nil, inlineManifest: String? = nil, direct: Bool = false) -> String? {
        guard let u = register(upstream, headers: headers, strip: strip, budget: budget, kind: "p.m3u8", lan: lan, direct: direct) else { return nil }
        if let token = Self.token(of: u) {
            lock.lock()
            if let hlsKey, hlsKey.count == 16 { routes[token]?.hlsKey = hlsKey }
            if let inlineManifest, !inlineManifest.isEmpty {
                routes[token]?.inlineManifest = inlineManifest
                routes[token]?.rootUpstream = upstream
            }
            lock.unlock()
        }
        return u
    }

    /// Proxy URL for a progressive MP4 (Range requests served chunk-wise from the prefetch cache).
    func mp4URL(_ upstream: String, headers: [String: String], budget: Int, direct: Bool = false) -> String? {
        register(upstream, headers: headers, strip: false, budget: budget, kind: "v.mp4", direct: direct)
    }

    /// Proxy URL for an encrypted (CENC AES-CTR) progressive MP4, decrypted range by range as it is served,
    /// so playback starts without downloading the whole file. Call `prepareCENC` before handing it out.
    func cencMP4URL(_ upstream: String, headers: [String: String], key: String, budget: Int, direct: Bool = false) -> String? {
        guard let u = register(upstream, headers: headers, strip: false, budget: budget, kind: "v.mp4", direct: direct),
              let token = Self.token(of: u) else { return nil }
        lock.lock(); routes[token]?.cencKey = key; routes[token]?.chunk = 262_144; lock.unlock()
        return u
    }

    /// Reads the CENC header (`moov`) of a `cencMP4URL` and builds its decryptor. Throws when the file
    /// can't be streamed (moov after mdat, fragmented) — the caller then falls back to a full download.
    func prepareCENC(_ proxied: String) async throws {
        guard let token = Self.token(of: proxied), let rt = route(token), let key = rt.cencKey,
              let q = URL(string: proxied)?.query, q.hasPrefix("u="), let up = Self.unb64(String(q.dropFirst(2))),
              let url = URL(string: up) else { throw URLError(.badURL) }
        if rt.cenc != nil { return }
        let total = try await mp4Length(token, url, rt)
        let chunk = rt.chunk
        var header: [UInt8] = []
        for i in 0..<((total + chunk - 1) / chunk) {
            header += try await mp4Chunk(token, url, rt, i, total)
            switch CENCDecryptor.moovLocation(header) {
            case .more: continue
            case .tail: throw CENCDecryptor.Failure.malformed("moov 在 mdat 之后")
            case .end(let end):
                guard end <= header.count else { continue }
                guard let plan = try CENCDecryptor.rangePlan(header: Array(header.prefix(end)), keyHex: key) else {
                    throw CENCDecryptor.Failure.malformed("无法流式解密")
                }
                lock.lock(); routes[token]?.cenc = plan; lock.unlock()
                return
            }
        }
        throw CENCDecryptor.Failure.malformed("缺少 moov")
    }

    /// Proxy URL for a TDLib video: `http://127.0.0.1:<port>/tg/<file id>`, served to AVPlayer as a plain
    /// progressive file. Range requests download only the requested window through TDLib (any offset, so
    /// `moov` at the end works); `budget` bytes are read ahead.
    func tdURL(_ ref: TDFileRef, budget: Int, source: TDFileStreamSource, chunk: Int = 1_048_576) -> String? {
        guard let port = start() else { return nil }
        let session = TDStreamSession(ref: ref, source: source, chunk: chunk, readAhead: budget > 0 ? budget : 16 * 1_048_576)
        lock.lock()
        let old = routes["tg-\(ref.id)"]?.td
        routes["tg-\(ref.id)"] = Route(headers: [:], strip: false, prefetcher: nil, td: session)
        lock.unlock()
        if let old { Task { await old.cancel() } }
        // `.mp4` extension: AVFoundation picks the container from the URL/Content-Type; extensionless URLs
        // are a classic "Cannot Open" (-11829) on device.
        return "http://\(Self.lanHost()):\(port)/tg/\(ref.id).mp4"
    }

    #if DEBUG
    /// Fault injection for reproducing on-device failures in the simulator (`STV_PROXY_FAULT=probe|chunk`).
    static var fault: String? = ProcessInfo.processInfo.environment["STV_PROXY_FAULT"]
    #endif

    func tdSession(_ token: String) -> TDStreamSession? { route(token)?.td }

    /// Register the external subtitles the synthetic master (see
    /// `master.m3u8` in `handle`) should expose as legible renditions
    /// on this route (1.0.57). Called by the coordinator only when the
    /// AVPlayer core is about to load the route; the plain `p.m3u8`
    /// route MPV uses is unaffected.
    func setPiPSubtitles(token: String, subtitles: [HGSubtitle]) {
        lock.lock()
        if var cur = routes[token], cur.pipSubtitles != subtitles {
            cur.pipSubtitles = subtitles
            cur.pipSubtitleData = [:]
            routes[token] = cur
        }
        lock.unlock()
    }

    private func register(_ upstream: String, headers: [String: String], strip: Bool, budget: Int, kind: String,strongToken:Bool=false, lan: Bool? = nil, direct: Bool = false) -> String? {
        guard let port = start() else { return nil }
        let token = strongToken ? UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased() : String(UUID().uuidString.prefix(8)).lowercased()
        let pf = budget > 0 ? makePrefetcher(token, budget, headers, strip, lan, direct) : nil
        lock.lock()
        var evicted: [(String, Route)] = []
        if routes.count >= 64 {
            let oldest = routes.sorted { $0.value.seq < $1.value.seq }.prefix(16)
            for (k, v) in oldest {
                routes.removeValue(forKey: k)
                evicted.append((k, v))
            }
        }
        nextSeq &+= 1
        routes[token] = Route(headers: headers, strip: strip, prefetcher: pf, lan: lan, direct: direct, seq: nextSeq)
        lock.unlock()
        for (k, r) in evicted {
            r.prefetcher?.stop()
            r.guardedNet?.cancel()
            if r.prefetcher != nil { PrefetchStore.shared.remove(k) }
            if let td = r.td { Task { await td.cancel() } }
        }
        return "http://\(Self.lanHost()):\(port)/\(token)/\(kind)?u=\(Self.b64(upstream))"
    }

    private func makePrefetcher(_ token: String, _ budget: Int, _ headers: [String: String], _ strip: Bool, _ lan: Bool?, _ direct: Bool = false) -> Prefetcher {
        let session = upstreamSession(direct: direct)
        // Segments whose bytes must be patched (fake image header) can only be served complete.
        // Bulk prefetch runs at graded task priority (0.4-0.6, chain/scrub
        // 0.75) on the session's 20 s idle timeout; a player-
        // urgent segment gets priority 1.0 and an 8 s idle timeout so a stuck connection fails
        // fast and the relay can retry on a fresh one instead of hanging on a dead CDN socket.
        let follow: @Sendable (PrefetchUnit, [String: String]) -> SegmentFeed = { unit, headers in
            SegmentFeed(session: session, request: LocalHLSProxy.request(unit.url, headers), lan: lan, priority: 0.5)
        }
        let followUrgent: @Sendable (PrefetchUnit, [String: String]) -> SegmentFeed = { unit, headers in
            var r = LocalHLSProxy.request(unit.url, headers)
            r.timeoutInterval = 8
            return SegmentFeed(session: session, request: r, lan: lan, priority: 1.0)
        }
        let open: (@Sendable (PrefetchUnit, [String: String]) -> SegmentFeed)? = strip ? nil : follow
        let openUrgent: (@Sendable (PrefetchUnit, [String: String]) -> SegmentFeed)? = strip ? nil : followUrgent
        return Prefetcher(token: token, budget: budget, headers: headers, open: open, openUrgent: openUrgent) { unit, headers in
            var r = Self.request(unit.url, headers)
            if let rg = unit.range { r.setValue("bytes=\(rg.lowerBound)-\(rg.upperBound)", forHTTPHeaderField: "Range") }
            let (d, resp) = try await session.data(for:r)
            let http = resp as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw URLError(.badServerResponse) }
            // Never cache a truncated body or an HTML/JSON/text error page served as HTTP 200:
            // it would poison this position and stall every replay at the same spot. Length is
            // checked on the raw body (before header stripping) and skipped for encoded bodies.
            guard stvIsCacheableSegment(d, mime: http?.mimeType, strictText: false) else {
                stvDiag("fetch not cacheable mime=\(http?.mimeType ?? "-") bytes=\(d.count) \(stvDiagTarget(unit.url))")
                throw URLError(.badServerResponse)
            }
            if let http, http.expectedContentLength > 0, http.value(forHTTPHeaderField: "Content-Encoding") == nil,
               unit.range == nil || status == 206, Int64(d.count) != http.expectedContentLength {
                stvDiag("fetch length mismatch got=\(d.count) expected=\(http.expectedContentLength) \(stvDiagTarget(unit.url))")
                throw URLError(.networkConnectionLost)
            }
            if let rg = unit.range, status == 200, d.count > rg.count { // server ignored Range
                return d.subdata(in: rg.lowerBound..<min(d.count, rg.upperBound + 1))
            }
            let unwrapped = Self.normalizeSegment(d, strip: strip)
            return unwrapped
        }
    }

    private static func request(_ url: URL, _ headers: [String: String]) -> URLRequest {
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if r.value(forHTTPHeaderField: "User-Agent") == nil { r.setValue(SiteHTTP.userAgent, forHTTPHeaderField: "User-Agent") }
        return r
    }

    /// Token of a proxy URL we issued (nil for anything else).
    static func token(of url: String) -> String? {
        guard let u = URL(string: url), LocalHLSProxy.isProxyHost(u.host) else { return nil }
        let segs = u.path.split(separator: "/")
        guard segs.count == 2 else { return nil }
        return segs[0] == "tg" ? "tg-\(tdFileId(segs[1]))" : String(segs[0])
    }

    /// `/tg/<id>` or `/tg/<id>.mp4` → `<id>`.
    static func tdFileId<S: StringProtocol>(_ seg: S) -> String {
        let s = String(seg)
        return s.hasSuffix(".mp4") ? String(s.dropLast(4)) : s
    }

    /// Turn on byte pre-buffering for an already issued token (SupJav resolves through the proxy itself).
    func enablePrefetch(_ token: String, budget: Int) {
        lock.lock(); defer { lock.unlock() }
        guard budget > 0, var r = routes[token], r.prefetcher == nil else { return }
        r.prefetcher = makePrefetcher(token, budget, r.headers, r.strip, r.lan)
        routes[token] = r
    }

    /// 0 while the server has not been needed.
    var boundPort: Int { lock.lock(); defer { lock.unlock() }; return Int(port) }

    /// True when `url` is not a `LocalHLSProxy` loopback URL, or when its bound port and route token are still live.
    func isLiveProxyURL(_ url: URL) -> Bool {
        guard LocalHLSProxy.isProxyHost(url.host) else { return true }
        guard let tok = Self.token(of: url.absoluteString) else { return true }
        let p = boundPort
        guard p > 0, url.port == p else { return false }
        return route(tok) != nil
    }

    /// True if a route token is currently registered.
    func hasRoute(_ token: String) -> Bool { route(token) != nil }

    /// Extracts the decoded upstream URL from a `LocalHLSProxy` URL (`?u=<b64>`).
    static func upstreamURL(of proxied: String) -> String? {
        guard let comps = URLComponents(string: proxied),
              let raw = comps.queryItems?.first(where: { $0.name == "u" })?.value else { return nil }
        return unb64(raw)
    }

    /// Probes the loopback listener and transparently rebinds (preferring the same port) if iOS revoked its socket in background.
    @discardableResult
    func ensureListening() -> UInt16? {
        startGate.lock()
        let snap = locked { (listener, port, wanted) }
        if !snap.2 {
            startGate.unlock()
            return nil
        }
        if let l = snap.0, snap.1 != 0 {
            if probeHealth(port: snap.1) {
                startGate.unlock()
                return snap.1
            }
            let detached = locked { () -> NWListener? in
                guard listener === l else { return nil }
                listener = nil
                port = 0
                return l
            }
            detached?.stateUpdateHandler = nil
            detached?.cancel()
        }
        startGate.unlock()
        return start()
    }

    func ensureListeningAsync() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = self?.ensureListening()
        }
    }

    deinit {
        for obs in lifecycleObservers { NotificationCenter.default.removeObserver(obs) }
        let l = locked { () -> NWListener? in
            wanted = false
            defer { listener = nil; port = 0 }
            return listener
        }
        l?.stateUpdateHandler = nil
        l?.cancel()
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    func setPosition(_ token: String, _ seconds: Double, seek: Bool = false) {
        route(token)?.prefetcher?.setPosition(seconds, seek: seek)
    }

    /// Scrub warm-up (1.0.43): low-priority download of the drag target segment.
    func speculatePosition(_ token: String, _ seconds: Double) {
        route(token)?.prefetcher?.speculatePosition(seconds)
    }

    func cancelSpeculation(_ token: String) { route(token)?.prefetcher?.cancelSpeculation() }

    /// Any stream's seek target currently owns the CDN (global urgent gate).
    var urgentGateActive: Bool { Prefetcher.urgentGateActive }

    /// Record an upstream segment auth failure (401/403/404) against its route.
    func recordSegmentAuthFailure(token: String, code: Int) {
        guard SegmentAuthFailure.isAuthCode(code) else { return }
        lock.lock(); routes[token]?.lastSegmentAuthFailure = (code, Date()); lock.unlock()
        stvDiag("segment auth failure code=\(code) token=\(token.prefix(4))")
    }

    private(set) var lastRefreshDiag = "none"
    func segmentAuthFailure(_ token: String) -> (code: Int, at: Date)? {
        route(token)?.lastSegmentAuthFailure
    }

    func setRefreshHandler(_ token: String,
                           _ handler: @escaping @Sendable () async throws -> RefreshedRoute) {
        lock.lock(); routes[token]?.refreshHandler = handler; lock.unlock()
    }

    /// Fresh URL for a segment whose request carries the old token.
    func refreshedSegmentURL(_ token: String, upstream: URL) -> URL? {
        let map = route(token)?.refreshedSegmentURLs
        // 1.0.71: re-resolve can land on a different CDN host, so the
        // host+path segment key misses and the refresh was wasted
        // (auth=403 persisted, item -1102, PiP removed). Fall back to
        // the segment filename, which is stable across hosts/tokens.
        return map?[PrefetchStore.segmentKey(upstream)]
            ?? map?["name:" + upstream.lastPathComponent]
    }

    /// Transparent token refresh (1.0.66): re-resolve the same stream
    /// and swap the route contents in place — inline manifest,
    /// headers, key, prefetch units (same keys keep cache/partials)
    /// and the old->new segment URL map. The route token and the
    /// rootUpstream alias AVPlayer holds stay untouched, so no item
    /// replacement happens and PiP survives. Single-flight; budget
    /// 4 per 180 s with a 5 s cooldown, then the caller replies the
    /// original error and the coordinator ladder takes over.
    func refreshRoute(_ token: String) async -> Bool {
        // 1.0.74: a cooldown refusal used to reply the original 403 to
        // AVPlayer (item -1102, PiP removed; 1.0.73 log refresh=budget).
        // Segment 403s arrive in bursts after a token dies: the first
        // refresh succeeds, queued old-URL requests 403 within the 5 s
        // cooldown and were refused. Wait the cooldown out instead, and
        // when the count budget is spent but a refresh recently
        // succeeded, let the caller retry the already-mapped fresh URL.
        while true {
            lock.lock()
            guard var rt = routes[token], let handler = rt.refreshHandler else {
                lastRefreshDiag = "no-handler"
                lock.unlock(); return false
            }
            if let task = rt.refreshTask { lock.unlock(); return await task.value }
            let now = Date()
            if let start = rt.refreshWindowStart, now.timeIntervalSince(start) > 180 {
                rt.refreshWindowStart = nil; rt.refreshCount = 0
            }
            if rt.refreshWindowStart == nil { rt.refreshWindowStart = now }
            if rt.refreshCount >= 4 {
                let reuse = rt.lastRefreshOKAt.map { now.timeIntervalSince($0) <= 180 } ?? false
                routes[token] = rt
                lastRefreshDiag = reuse ? "budget-reuse" : "budget-count"
                lock.unlock()
                stvDiag("route refresh budget spent reuse=\(reuse)")
                return reuse
            }
            if let last = rt.lastRefreshAt, now.timeIntervalSince(last) < 5 {
                routes[token] = rt; lock.unlock()
                try? await Task.sleep(nanoseconds: UInt64((5 - now.timeIntervalSince(last)) * 1_000_000_000))
                continue
            }
            routes[token] = rt; lock.unlock()
            return await startRefresh(token, rt: rt, handler: handler, now: now)
        }
    }

    private func startRefresh(_ token: String, rt initial: Route,
                              handler: @escaping @Sendable () async throws -> RefreshedRoute,
                              now: Date) async -> Bool {
        lock.lock()
        guard var rt = routes[token] else { lock.unlock(); return false }
        if let task = rt.refreshTask { lock.unlock(); return await task.value }
        _ = initial
        // Re-check after the unlock above: another caller may have
        // started a refresh (handled) or spent the budget meanwhile.
        if rt.refreshCount >= 4 || (rt.lastRefreshAt.map { now.timeIntervalSince($0) < 5 } ?? false) {
            lock.unlock(); return await refreshRoute(token)
        }
        rt.refreshCount += 1
        rt.lastRefreshAt = now
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            let started = Date()
            do {
                var fresh = try await handler()
                // Remote-manifest source: fetch the fresh playlist so
                // segment mapping works the same as inline (1.0.66).
                if fresh.inlineManifest == nil, let u = URL(string: fresh.rootUpstream) {
                    let got = try await SegmentFeed.fetch(
                        Self.request(u, fresh.headers),
                        session: self.upstreamControlSession(direct: self.route(token)?.direct ?? false),
                        limit: Self.maxPlaylist, lan: self.route(token)?.lan)
                    fresh.inlineManifest = String(decoding: got.data, as: UTF8.self)
                }
                return self.applyRefreshedRoute(token, fresh,
                                                elapsed: Date().timeIntervalSince(started))
            } catch {
                self.lastRefreshDiag = "failed"
                stvDiag("route refresh failed \(error.localizedDescription)")
                self.lock.lock(); self.routes[token]?.refreshTask = nil; self.lock.unlock()
                return false
            }
        }
        rt.refreshTask = task
        routes[token] = rt
        lock.unlock()
        return await task.value
    }

    private func applyRefreshedRoute(_ token: String, _ fresh: RefreshedRoute,
                                     elapsed: TimeInterval) -> Bool {
        // Media units from the fresh manifest: inline text may be a
        // master carrying data: sub-playlists (Javrate) — decode the
        // first non-subtitle one; a plain media playlist parses as is.
        var mediaText: String? = nil
        var mediaBase: URL? = URL(string: fresh.rootUpstream)
        if let inline = fresh.inlineManifest {
            if let units = mediaBase.flatMap({ HLSMedia.parse(inline, base: $0) }), !units.isEmpty {
                mediaText = inline
            } else {
                for raw in inline.split(separator: "\n") {
                    let line = raw.trimmingCharacters(in: .whitespaces)
                    if let decoded = Self.decodeDataPlaylist(line) {
                        mediaText = decoded; break
                    }
                }
            }
        }
        let units: [PrefetchUnit]? = mediaText.flatMap { text in
            mediaBase.flatMap { HLSMedia.parse(text, base: $0) }
        }
        lock.lock()
        guard var rt = routes[token] else { lock.unlock(); return false }
        rt.headers = fresh.headers
        rt.rootUpstream = fresh.rootUpstream
        if units != nil { rt.lastRefreshOKAt = Date() }
        if let inline = fresh.inlineManifest { rt.inlineManifest = inline }
        if let key = fresh.hlsKey { rt.hlsKey = key }
        rt.rootPlaylistCache = nil
        rt.lastSegmentAuthFailure = nil
        if let units {
            for u in units {
                rt.refreshedSegmentURLs[u.key] = u.url
                rt.refreshedSegmentURLs["name:" + u.url.lastPathComponent] = u.url
            }
        }
        // Inline sub-playlist entries keep their ids (AVPlayer holds
        // p.m3u8?d=<id>); swap the video media text in place.
        if let mediaText {
            for (id, entry) in rt.inlineSubPlaylists where !entry.isSubtitle && !entry.isRendition {
                rt.inlineSubPlaylists[id] = InlineSubPlaylist(
                    text: mediaText, base: mediaBase ?? entry.base,
                    isSubtitle: false, isRendition: false)
            }
        }
        let pf = rt.prefetcher
        rt.refreshTask = nil
        routes[token] = rt
        lock.unlock()
        pf?.updateHeaders(fresh.headers)
        if let units { pf?.setUnits(units) }
        lastRefreshDiag = "ok-units\(units?.count ?? 0)"
        stvDiag("route refresh ok units=\(units?.count ?? 0) elapsed=\(String(format: "%.1f", elapsed))s")
        return units != nil
    }

    /// Any segment success clears a recorded auth failure (1.0.52b): a
    /// hedged/parallel loser answering 403 must not mark the token dead
    /// when another connection for the same segment succeeded.
    func clearSegmentAuthFailure(token: String) {
        lock.lock()
        if routes[token]?.lastSegmentAuthFailure != nil {
            routes[token]?.lastSegmentAuthFailure = nil
        }
        lock.unlock()
    }

    /// Record a successful segment head for auth-clearing and Range
    /// learning: 206 observed, and token reuse proven by a second
    /// successful request (different segment path, or a Range resume of
    /// the same segment) on the same host.
    func noteSegmentSuccess(token: String?, url: URL?, statusCode: Int, isRangeResume: Bool = false) {
        guard let token, let url, let host = url.host else { return }
        lock.lock()
        defer { lock.unlock() }
        guard routes[token] != nil else { return }
        routes[token]?.lastSegmentAuthFailure = nil
        if statusCode == 206 { routes[token]?.range206Hosts.insert(host) }
        var paths = routes[token]?.successPathsByHost[host] ?? []
        let isNewPath = !paths.contains(url.path)
        if paths.count < 64 { paths.insert(url.path) }
        routes[token]?.successPathsByHost[host] = paths
        if isRangeResume || (isNewPath && paths.count >= 2) {
            routes[token]?.rangeReusableHosts.insert(host)
        }
    }

    func rangeParallelAllowed(token: String?, url: URL?, knownBytes: Int, prefixBytes: Int) -> Bool {
        guard let token, let host = url?.host, let rt = route(token) else { return false }
        return RangeParallelPolicy.shouldEnable(
            observed206: rt.range206Hosts.contains(host),
            tokenReusable: rt.rangeReusableHosts.contains(host),
            disabled: rt.rangeDisabledHosts.contains(host),
            knownBytes: knownBytes, prefixBytes: prefixBytes)
    }

    /// A parallel slice was refused: disable Range-parallel for this host
    /// on this route. Deliberately does NOT record an auth failure.
    func disableRangeParallel(token: String?, url: URL?, statusCode: Int) {
        guard let token, let host = url?.host else { return }
        lock.lock(); routes[token]?.rangeDisabledHosts.insert(host); lock.unlock()
        stvDiag("range-parallel disabled host=\(host) status=\(statusCode)")
    }

    /// Bytes downloaded for a route so far (watchdog progress signal; nil without prefetcher).
    func downloadProgress(_ token: String) -> Int? {
        route(token)?.prefetcher?.downloadProgressBytes
    }

    /// Full watchdog sample: bytes on every path (tail-resume included),
    /// freshest byte age, urgent-target bytes (1.0.45).
    func progressSample(_ token: String) -> (bytes: Int, lastByteAge: TimeInterval?, targetReceived: Int?)? {
        route(token)?.prefetcher?.progressSample()
    }

    /// First frame on screen: s+1 chain may start (1.0.45).
    func noteFirstFrame(_ token: String) {
        route(token)?.prefetcher?.noteUrgentFirstFrame()
    }

    /// Trickle-cancel budget for relays without a prefetcher, keyed by
    /// segment and kept across relays (1.0.45) instead of resetting per relay.
    private var localTrickleCancels: [String: Int] = [:]
    func claimLocalTrickleCancel(key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if localTrickleCancels.count > 512 { localTrickleCancels = [:] }
        let used = localTrickleCancels[key] ?? 0
        guard TrickleCancelBudgetPolicy.canCancel(used: used) else { return false }
        localTrickleCancels[key] = used + 1
        return true
    }

    func setPaused(_ token: String, _ paused: Bool) { route(token)?.prefetcher?.setPaused(paused) }

    func status(_ token: String) -> (bytes: Int, until: Double, total: Int, lowStorage: Bool)? {
        guard let p = route(token)?.prefetcher else { return nil }
        let s = p.status()
        return (s.bytes, s.until, s.total, p.lowStorage)
    }

    /// MP4 chunk count (0 until the length is known).
    func mp4Chunks(_ token: String) -> Int {
        guard let r = route(token), let n = r.length else { return 0 }
        return (n + r.chunk - 1) / r.chunk
    }

    /// Leaving the player: stop downloads and drop this stream's cache.
    func adoptCache(from old: String, to new: String) { PrefetchStore.shared.adopt(from: old, to: new) }

    func release(_ token: String, keepCache: Bool = false) {
        lock.lock(); let r = routes.removeValue(forKey: token); lock.unlock()
        r?.prefetcher?.stop()
        r?.guardedNet?.cancel()
        if r?.prefetcher != nil, !keepCache { PrefetchStore.shared.remove(token) }
        if let td = r?.td { Task { await td.cancel() } }
    }

    private func start() -> UInt16? {
        startGate.lock(); defer { startGate.unlock() }
        let (existingPort, savedPort) = locked { () -> (UInt16, UInt16) in
            wanted = true
            return (listener != nil ? port : 0, preferredPort)
        }
        if existingPort != 0 { return existingPort }
        watchLifecycle()
        if savedPort != 0, let target = NWEndpoint.Port(rawValue: savedPort) {
            for attempt in 0..<3 {
                if let p = bindListener(port: target, allowReuse: true) { return p }
                if attempt < 2 { Thread.sleep(forTimeInterval: 0.1) }
            }
        }
        return bindListener(port: .any, allowReuse: true)
    }

    static func isProxyHost(_ host: String?) -> Bool {
        guard let host else { return false }
        if host == "127.0.0.1" || host == "localhost" { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168)
    }

    static func lanHost() -> String {
        var addr: String? = nil
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0 {
            var ptr = ifaddr
            while let cur = ptr {
                let name = String(cString: cur.pointee.ifa_name)
                if name == "en0", let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        addr = String(cString: host)
                    }
                }
                ptr = cur.pointee.ifa_next
            }
            freeifaddrs(ifaddr)
        }
        return addr ?? "127.0.0.1"
    }

    private func bindListener(port targetPort: NWEndpoint.Port, allowReuse: Bool) -> UInt16? {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: "0.0.0.0", port: targetPort) // AirPlay: TV fetches segments from phone LAN IP
        params.allowLocalEndpointReuse = allowReuse
        guard let l = try? NWListener(using: params) else { return nil }
        let ready = DispatchSemaphore(value: 0)
        final class ReadyBox: @unchecked Sendable { var ok = false; var waiting = true }
        let box = ReadyBox()
        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .ready:
                if box.waiting { box.ok = true; box.waiting = false; ready.signal() }
            case .waiting, .failed, .cancelled:
                if box.waiting {
                    box.waiting = false
                    ready.signal()
                } else if let self, let l {
                    // iOS revokes or suspends listening sockets in background; rebind proactively on the same port.
                    self.lost(l)
                }
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        let isReady = queue.sync { box.waiting = false; return box.ok }
        guard isReady, let p = l.port?.rawValue, p != 0 else {
            l.stateUpdateHandler = nil
            l.cancel()
            return nil
        }
        locked { listener = l; port = p; preferredPort = p }
        return p
    }

    private func lost(_ l: NWListener) {
        let shouldRestart = locked { () -> Bool in
            guard listener === l else { return false }
            listener = nil
            port = 0
            return wanted
        }
        l.stateUpdateHandler = nil
        l.cancel()
        if shouldRestart {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) { [weak self] in
                _ = self?.start()
            }
        }
    }

    private func watchLifecycle() {
        let needsInstall = locked { lifecycleObservers.isEmpty }
        guard needsInstall else { return }
        let nc = NotificationCenter.default
        let fg = nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.ensureListeningAsync()
        }
        let act = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.ensureListeningAsync()
        }
        locked {
            if lifecycleObservers.isEmpty {
                lifecycleObservers = [fg, act]
            } else {
                nc.removeObserver(fg)
                nc.removeObserver(act)
            }
        }
    }

    private func probeHealth(port targetPort: UInt16) -> Bool {
        guard let p = NWEndpoint.Port(rawValue: targetPort) else { return false }
        let c = NWConnection(host: "127.0.0.1", port: p, using: .tcp)
        let answered = DispatchSemaphore(value: 0)
        final class Flag: @unchecked Sendable { var done = false; var ok = false }
        let flag = Flag()
        let finish: (Bool) -> Void = { ok in
            guard !flag.done else { return }
            flag.done = true
            flag.ok = ok
            answered.signal()
        }
        c.stateUpdateHandler = { state in
            switch state {
            case .ready:
                c.send(content: Data("GET /_health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8), completion: .idempotent)
                c.receive(minimumIncompleteLength: 1, maximumLength: 128) { d, _, _, _ in
                    finish(d?.isEmpty == false)
                }
            case .failed, .cancelled:
                finish(false)
            default: break
            }
        }
        c.start(queue: probeQueue)
        _ = answered.wait(timeout: .now() + 1.0)
        let ok = probeQueue.sync { flag.done = true; return flag.ok }
        c.cancel()
        return ok
    }

    #if DEBUG
    /// Simulates iOS silently tearing down the listening socket in background for unit tests.
    func debugDropListenerForTesting() {
        let l = locked { () -> NWListener? in
            defer { listener = nil; port = 0 }
            return listener
        }
        l?.stateUpdateHandler = nil
        l?.cancel()
    }
    #endif

    // MARK: Connection

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, err in
            guard let self else { c.cancel(); return }
            var buf = acc
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                Task { await self.handle(c, head) }
            } else if done || err != nil || buf.count > 65_536 {
                c.cancel()
            } else {
                self.read(c, buf)
            }
        }
    }

    private func handle(_ c: NWConnection, _ head: String) async {
        let lines = head.split(separator: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        let rangeHeader = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else { return reply(c, 405, "text/plain", Data()) }
        let isHead = parts[0] == "HEAD"
        let target = String(parts[1])
        #if DEBUG
        NSLog("%@", "[STV] proxy \(parts[0]) \(target.prefix(40)) range=\(rangeHeader ?? "-")")
        #endif
        let comps = target.split(separator: "?", maxSplits: 1).map(String.init)
        if comps[0] == "/_health" { return reply(c, 200, "text/plain", Data("ok".utf8), head: isHead) }
        let segs = comps[0].split(separator: "/").map(String.init)
        if segs.count == 2, segs[0] == "tg" {
            guard let td = route("tg-\(Self.tdFileId(segs[1]))")?.td else { return reply(c, 404, "text/plain", Data(), head: isHead) }
            return await serveTD(c, td, range: rangeHeader, head: isHead)
        }
        if segs.count == 2, segs[1] == "k.key" {
            guard let key = route(segs[0])?.hlsKey else { return reply(c, 404, "text/plain", Data(), head: isHead) }
            return reply(c, 200, "application/octet-stream", key, head: isHead)
        }
        let query = comps.count == 2 ? comps[1] : nil
        // Synthetic subtitle master / rendition playlist / WebVTT segment
        // (1.0.57 PiP subtitles). Only AVPlayer is handed master.m3u8;
        // rendition requests ride the control session and never touch
        // the urgent gate or prefetch units.
        if segs.count == 2, segs[1] == "master.m3u8" {
            return await serveSyntheticMaster(c, token: segs[0], query: query, head: isHead)
        }
        if segs.count == 2, segs[1] == "sub.m3u8" || segs[1] == "sub.vtt" || segs[1] == "sub.srt" {
            return await serveSyntheticSubtitle(c, token: segs[0], kind: segs[1], query: query, head: isHead)
        }
        if segs.count == 2, segs[1] == "p.m3u8", let inlineID = Self.queryValue("d", in: query) {
            guard let rt = route(segs[0]), let entry = rt.inlineSubPlaylists[inlineID] else {
                return reply(c, 404, "text/plain", Data(), head: isHead)
            }
            if let root = rt.rootUpstream {
                do { try await LanPolicy.check(root, lan: rt.lan) } catch { return reply(c, 403, "text/plain", Data(error.localizedDescription.utf8), head: isHead) }
            }
            let activePort = locked { port != 0 ? port : preferredPort }
            let original = (rt.guardedNet != nil || entry.isSubtitle) ? entry.text : HLSAdFilter.apply(entry.text, base: entry.base)
            do {
                if !entry.isSubtitle, !entry.isRendition, let pf = rt.prefetcher, let units = HLSMedia.parse(original, base: entry.base), units.allSatisfy({ $0.range == nil }), await permitted(units, rt.lan) {
                    pf.setUnits(units)
                }
                let text = try rewriteAndStore(original, base: entry.base, token: segs[0], activePort: activePort, route: rt, isSubtitlePlaylist: entry.isSubtitle, isRenditionPlaylist: entry.isRendition || entry.isSubtitle)
                let start = Self.queryValue("xstart", in: query).flatMap { Double($0) } ?? 0
                return reply(c, 200, "application/vnd.apple.mpegurl", Data(Self.playlistWithStart(text, start: start).utf8), head: isHead)
            } catch {
                return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: isHead)
            }
        }
        let encodedUpstream = Self.queryValue("u", in: query)
        guard segs.count == 2, let encodedUpstream,
              let upstream = Self.unb64(encodedUpstream), let rawURL = URL(string: upstream) ?? upstream.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)),
              rawURL.scheme == "https" || rawURL.scheme == "http" else { return reply(c, 404, "text/plain", Data(), head: isHead) }
        guard let rt = route(segs[0]) else { return reply(c, 404, "text/plain", Data(), head: isHead) }
        // 1.0.74: AVPlayer keeps requesting segments from the playlist
        // it parsed before a token refresh, so u= carries the dead
        // token. Map segment/resource requests to the refreshed URL up
        // front; every downstream path (follow feed, relay resume,
        // hedge, generic fetch) then uses the fresh address instead of
        // 403ing again and burning the refresh budget.
        let url = (segs[1] == "s.ts" || segs[1] == "r")
            ? (refreshedSegmentURL(segs[0], upstream: rawURL) ?? rawURL) : rawURL
        do { try await LanPolicy.check(url.absoluteString, lan: rt.lan) } catch { return reply(c, 403, "text/plain", Data(error.localizedDescription.utf8), head: isHead) }
        let activePort = locked { port != 0 ? port : preferredPort }
        let headers = rt.headers
        if segs[1] == "v.mp4" || (rt.guardedNet != nil && segs[1].hasPrefix("v.")) { return await serveMP4(c, token: segs[0], url: url, route: rt, range: rangeHeader, head: isHead) }
        let session = upstreamSession(direct: rt.direct), controlSession = upstreamControlSession(direct: rt.direct), lan = rt.lan
        if segs[1] == "p.m3u8", let inline = rt.inlineManifest, rt.rootUpstream == upstream {
            guard Self.isValidPlaylist(inline) else {
                return reply(c, 502, "text/plain", Data("upstream did not return a valid HLS playlist".utf8), head: isHead)
            }
            do {
                let original = HLSAdFilter.apply(inline, base: url)
                if let pf = rt.prefetcher, let units = HLSMedia.parse(original, base: url), units.allSatisfy({ $0.range == nil }), await permitted(units, lan) {
                    pf.setUnits(units)
                }
                let text = try rewriteAndStore(original, base: url, token: segs[0], activePort: activePort, route: rt)
                let start = Self.queryValue("xstart", in: query).flatMap { Double($0) } ?? 0
                return reply(c, 200, "application/vnd.apple.mpegurl", Data(Self.playlistWithStart(text, start: start).utf8), head: isHead)
            } catch {
                return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: isHead)
            }
        }
        // Head-hedge opener (1.0.52b): a fresh parallel connection for the
        // same segment, opened only if the first head is late/fails.
        let hedgeOpen: @Sendable () -> SegmentFeed? = {
            var r = LocalHLSProxy.request(url, headers)
            r.timeoutInterval = 8
            return SegmentFeed(session: session, request: r, keep: false, lan: lan, priority: 1.0)
        }
        let needsImageNormalize = rt.unwrapPNG || Self.imageSegmentExtensions.contains(url.pathExtension.lowercased())
        // Rendition (audio/subtitle/I-frame) segments ride the control path: they must not
        // enter urgent-exclusive and cancel the video seek target's downloads.
        let isRenditionSeg = Self.queryValue("rend", in: query) == "1"
        if let slice = Self.slice(rangeHeader), segs[1] == "s.ts" || segs[1] == "r", !rt.strip, !rt.unwrapPNG, rt.guardedNet == nil {
            // Any slice (from 0 or mid-segment) of a whole segment goes through the
            // prefetcher first: cache hit sliced locally, otherwise join/start the urgent
            // feed and cut the slice out of it. The old from>0 path opened a side download
            // that bypassed the cache, feed de-duplication and urgent bookkeeping.
            if segs[1] == "s.ts", !isRenditionSeg, !needsImageNormalize, let pf = rt.prefetcher {
                let unit = pf.resolveUnit(upstream: url)
                if unit.range == nil {
                    if let d = pf.cached(unit.key) {
                        guard slice.from < d.count else { return reply(c, 416, "text/plain", Data(), head: isHead) }
                        let end = min(slice.to ?? d.count - 1, d.count - 1)
                        pf.endUrgentExclusive(for: unit.key)
                        return reply(c, 206, "video/mp2t", d.subdata(in: slice.from..<(end + 1)), head: isHead,
                                     extraHeaders: ["Content-Range: bytes \(slice.from)-\(end)/\(d.count)"])
                    }
                    if !isHead, let feed = pf.follow(unit, urgent: true) {
                        return await relay(c, feed, slice: slice, resume: (url, headers, lan, rt.direct),
                                           onHeadFail: { pf.dropFeed(for: unit.key, $0) },
                                           onClientAbort: { pf.releaseFollow(unit, $0) },
                                           onRelayEnd: { pf.endUrgentExclusive(for: unit.key) },
                                           onFirstByte: { pf.noteUrgentFirstByte(for: unit.key) },
                                           headTimeout: RelayPacing.headFirstWindowSeconds, token: segs[0], segmentDuration: unit.duration,
                                           claimTrickleCancel: { pf.claimTrickleCancel(for: unit.key) },
                                           onTailFeed: { pf.registerTailFeed(key: unit.key, feed: $0) },
                                           onPartial: { pf.storePartial(key: unit.key, data: $0, expected: $1) },
                                           onComplete: { pf.storeCompletedSegment(key: unit.key, data: $0, mime: $1) },
                                           hedgeOpen: hedgeOpen, upstream: url, retry: { pf.follow(unit, urgent: true) })
                    }
                }
            }
            // A slice of a bigger file (EXT-X-BYTERANGE, including PNG-prefixed segments whose byte range
            // already skips the fake header) passes through as 206 Partial Content. The player is
            // still waiting on it, so bulk prefetch yields and the request runs urgent —
            // unless it is a rendition segment, which never touches the urgent gate.
            let sliceKey = rt.prefetcher?.resolveUnit(upstream: url).key ?? PrefetchStore.segmentKey(url)
            let noteUrgent = segs[1] == "s.ts" && !isRenditionSeg && !isHead
            if noteUrgent { rt.prefetcher?.noteUrgentPlayerRequest(key: sliceKey) }
            var req = Self.request(url, headers)
            req.timeoutInterval = 8
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
            let sliced = req
            let sliceSession: URLSession = isRenditionSeg ? controlSession : session
            let openSlice: @Sendable () -> SegmentFeed? = {
                SegmentFeed(session: sliceSession, request: sliced, keep: false, lan: lan, priority: 1.0)
            }
            let sliceType: String = segs[1] == "s.ts" ? "video/mp2t" : "application/octet-stream"
            let slicePrefetcher = rt.prefetcher
            var claimSlice: (@Sendable () -> Bool)? = nil
            var tailSlice: (@Sendable (SegmentFeed?) -> Void)? = nil
            if let pf = slicePrefetcher {
                claimSlice = { pf.claimTrickleCancel(for: sliceKey) }
                tailSlice = { feed in pf.registerTailFeed(key: sliceKey, feed: feed) }
            }
            var hedgeSlice: (@Sendable () -> SegmentFeed?)? = nil
            if !isRenditionSeg { hedgeSlice = openSlice }
            let endSlice: @Sendable () -> Void = {
                if noteUrgent { slicePrefetcher?.endUrgentExclusive(for: sliceKey) }
            }
            return await relay(c, openSlice(), slice: slice, type: sliceType, own: true, head: isHead,
                               onRelayEnd: endSlice,
                               headTimeout: RelayPacing.headFirstWindowSeconds, token: segs[0],
                               claimTrickleCancel: claimSlice,
                               onTailFeed: tailSlice,
                               hedgeOpen: hedgeSlice, upstream: url, retry: openSlice)
        }
        if segs[1] == "s.ts", !isRenditionSeg, !needsImageNormalize, let pf = rt.prefetcher {
            let unit = pf.resolveUnit(upstream: url)
            if let d = pf.cached(unit.key) {
                pf.endUrgentExclusive(for: unit.key)
                return reply(c, 200, "video/mp2t", d, head: isHead)
            }
            if !isHead, let partial = pf.partialSegment(key: unit.key) {
                pf.noteUrgentPlayerRequest(key: unit.key)
                return await relay(c, nil, resume: (url, headers, lan, rt.direct),
                                   onRelayEnd: { pf.endUrgentExclusive(for: unit.key) },
                                   onFirstByte: { pf.noteUrgentFirstByte(for: unit.key) },
                                   headTimeout: RelayPacing.headFirstWindowSeconds, token: segs[0], segmentDuration: unit.duration,
                                   claimTrickleCancel: { pf.claimTrickleCancel(for: unit.key) },
                                   onTailFeed: { pf.registerTailFeed(key: unit.key, feed: $0) },
                                   onPartial: { pf.storePartial(key: unit.key, data: $0, expected: $1) },
                                   onComplete: { pf.storeCompletedSegment(key: unit.key, data: $0, mime: $1) },
                                   initialPartial: partial,
                                   retry: { () -> SegmentFeed? in nil })
            }
            if !isHead, let feed = pf.follow(unit, urgent: true) {
                return await relay(c, feed, resume: (url, headers, lan, rt.direct),
                                   onHeadFail: { pf.dropFeed(for: unit.key, $0) },
                                   onClientAbort: { pf.releaseFollow(unit, $0) },
                                   onRelayEnd: { pf.endUrgentExclusive(for: unit.key) },
                                   onFirstByte: { pf.noteUrgentFirstByte(for: unit.key) },
                                   headTimeout: RelayPacing.headFirstWindowSeconds, token: segs[0], segmentDuration: unit.duration,
                                   claimTrickleCancel: { pf.claimTrickleCancel(for: unit.key) },
                                   onTailFeed: { pf.registerTailFeed(key: unit.key, feed: $0) },
                                   onPartial: { pf.storePartial(key: unit.key, data: $0, expected: $1) },
                                   onComplete: { pf.storeCompletedSegment(key: unit.key, data: $0, mime: $1) },
                                   hedgeOpen: hedgeOpen, upstream: url, retry: { pf.follow(unit, urgent: true) })
            }
            // No feed (strip sites serve complete, HEAD): urgent bookkeeping in `follow` still
            // ran for GET; release the exclusive state once the segment is in hand.
            do {
                let d = try await pf.data(for: unit.key, fallback: unit)
                pf.endUrgentExclusive(for: unit.key)
                return reply(c, 200, "video/mp2t", d, head: isHead)
            } catch {
                if let st = error as? SegmentFeed.Status { recordSegmentAuthFailure(token: segs[0], code: st.code) }
                // 1.0.70: this complete-segment path replied the 403
                // straight to AVPlayer (item -1102, PiP removed) with
                // no transparent refresh — only the relay head path
                // refreshed. Refresh in place and retry once.
                var authCode = (error as? SegmentFeed.Status)?.code ?? 0
                // 1.0.74: retry twice — the first refreshed token can
                // itself be refused (rotation race); replying that 403
                // fails the item and removes PiP.
                for _ in 0..<2 where [401, 403, 404, 410].contains(authCode) {
                    guard await refreshRoute(segs[0]) else { break }
                    let freshUnit = pf.resolveUnit(upstream: url)
                    do {
                        let d = try await pf.data(for: freshUnit.key, fallback: freshUnit)
                        pf.endUrgentExclusive(for: unit.key)
                        return reply(c, 200, "video/mp2t", d, head: isHead)
                    } catch {
                        authCode = (error as? SegmentFeed.Status)?.code ?? 0
                    }
                }
                pf.endUrgentExclusive(for: unit.key)
                return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: isHead)
            }
        }
        if segs[1] == "s.ts", !rt.strip, !needsImageNormalize, rt.guardedNet == nil {
            var req = Self.request(url, headers)
            req.timeoutInterval = 8
            let urgentReq = req
            // Rendition segments use the control session, isolated from bulk/urgent video.
            let urgentSession: URLSession = isRenditionSeg ? controlSession : session
            let openUrgent: @Sendable () -> SegmentFeed? = {
                SegmentFeed(session: urgentSession, request: urgentReq, keep: false, lan: lan, priority: 1.0)
            }
            var hedgeUrgent: (@Sendable () -> SegmentFeed?)? = nil
            if !isRenditionSeg { hedgeUrgent = openUrgent }
            return await relay(c, openUrgent(), own: true, head: isHead, resume: (url, headers, lan, rt.direct), headTimeout: RelayPacing.headFirstWindowSeconds, token: segs[0], hedgeOpen: hedgeUrgent, upstream: url, retry: openUrgent)
        }
        if segs[1] == "r" {
            if let cached = route(segs[0])?.resources[upstream] {
                return reply(c, 200, cached.mime, cached.data, head: isHead)
            }
            if let pending = route(segs[0])?.inFlightResources[upstream], let got = await pending.value {
                return reply(c, 200, got.mime, got.data, head: isHead)
            }
        }
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if r.value(forHTTPHeaderField: "User-Agent") == nil { r.setValue(SiteHTTP.userAgent, forHTTPHeaderField: "User-Agent") }
        let isControl = segs[1] == "p.m3u8" || segs[1] == "r"
        do {
            let d: Data, resp: URLResponse
            // Root playlist already fetched seconds ago while building the
            // synthetic subtitle master (1.0.57): serve the variant from
            // that copy instead of fetching the same playlist twice.
            let cachedRoot: (data: Data, base: URL)? = {
                guard segs[1] == "p.m3u8", rt.guardedNet == nil,
                      let cache = route(segs[0])?.rootPlaylistCache,
                      cache.upstream == upstream,
                      Date().timeIntervalSince(cache.at) < 60 else { return nil }
                return (cache.data, cache.base)
            }()
            if let cachedRoot {
                d = cachedRoot.data
                resp = HTTPURLResponse(url: cachedRoot.base, statusCode: 200,
                                       httpVersion: nil, headerFields: nil) ?? URLResponse()
            } else if rt.guardedNet == nil {
                let got = try await fetchWithRetry(r, session: isControl ? controlSession : session,
                                                   limit: segs[1] == "p.m3u8" ? Self.maxPlaylist : SegmentFeed.limit,
                                                   lan: lan, attempts: isControl ? 3 : 2)
                (d, resp) = (got.data, got.response)
            } else { (d, resp) = try await data(for:r,route:rt) }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw SegmentFeed.Status(code: status) }
            let final = resp.url ?? url
            switch segs[1] {
            case "p.m3u8":
                let payload: Data
                if Self.isPNG(d) {
                    payload = Self.unwrapRoUdPNG(d, maxBytes: Self.maxPlaylist)
                    lock.lock(); routes[segs[0]]?.unwrapPNG = true; lock.unlock()
                } else {
                    payload = d
                }
                let rawPlaylist = String(decoding: payload, as: UTF8.self)
                // Reject HTML/JSON/binary non-M3U8 payloads returned with HTTP 200 instead of serving corrupted
                // `200 OK application/vnd.apple.mpegurl` garbage (which causes MPV -17 and AVPlayer Cannot Open).
                guard Self.isValidPlaylist(rawPlaylist) else {
                    return reply(c, 502, "text/plain", Data("upstream did not return a valid HLS playlist".utf8), head: isHead)
                }
                let original = rt.guardedNet != nil ? rawPlaylist : HLSAdFilter.apply(rawPlaylist, base: final)
                let text = try rewriteAndStore(original, base: final, token: segs[0], activePort: activePort, route: rt,
                                               isRenditionPlaylist: Self.queryValue("rend", in: query) == "1")
                let start = Self.queryValue("xstart", in: query).flatMap { Double($0) } ?? 0
                reply(c, 200, "application/vnd.apple.mpegurl", Data(Self.playlistWithStart(text, start: start).utf8), head: isHead)
                let keyURL = (rt.guardedNet == nil && rt.hlsKey == nil) ? Self.firstKeyURL(in: original, base: final) : nil
                // Subtitle/audio rendition playlists must not replace the video
                // prefetch units (urgent segment requests would miss the index
                // and bulk prefetch would compete with the seek target).
                let shouldPrefetch = !Self.isPNG(d) && rt.prefetcher != nil && Self.queryValue("rend", in: query) != "1"
                if keyURL != nil || shouldPrefetch {
                    let token = segs[0]
                    Task(priority: .userInitiated) { [weak self] in
                        guard let self else { return }
                        if let keyURL {
                            await self.warmControlResource(keyURL, token: token, headers: headers, lan: lan)
                        }
                        if shouldPrefetch, let pf = self.route(token)?.prefetcher,
                           let units = HLSMedia.parse(original, base: final), units.allSatisfy({ $0.range == nil }),
                           await self.permitted(units, lan) {
                            pf.setUnits(units)   // start bulk .ts prefetch AFTER key warm-up so key.key is never starved
                        }
                    }
                }
            case "s.ts":
                let normalized = Self.normalizeSegment(d, strip: rt.strip)
                reply(c, 200, "video/mp2t", normalized, head: isHead)
            default:
                let mime = (resp as? HTTPURLResponse)?.mimeType ?? "application/octet-stream"
                if segs[1] == "r", d.count <= (256 << 10) {
                    lock.lock()
                    if var cur = routes[segs[0]], cur.resources.count < 16 {
                        cur.resources[upstream] = (mime, d)
                        routes[segs[0]] = cur
                    }
                    lock.unlock()
                }
                reply(c, 200, mime, d, head: isHead)
            }
        } catch {
            // 1.0.74: generic fetch (no prefetcher / playlist / resource)
            // replied auth failures straight to the player. Refresh in
            // place and retry once with the fresh address.
            let authCode = (error as? SegmentFeed.Status)?.code ?? 0
            if [401, 403, 404, 410].contains(authCode), rt.guardedNet == nil,
               await refreshRoute(segs[0]), let fresh = route(segs[0]) {
                let retryURL: URL? = segs[1] == "p.m3u8"
                    ? fresh.rootUpstream.flatMap(URL.init(string:))
                    : refreshedSegmentURL(segs[0], upstream: url)
                if let retryURL {
                    var rr = Self.request(retryURL, fresh.headers)
                    rr.timeoutInterval = 8
                    if let got = try? await fetchWithRetry(rr, session: isControl ? controlSession : session,
                                                           limit: segs[1] == "p.m3u8" ? Self.maxPlaylist : SegmentFeed.limit,
                                                           lan: lan, attempts: 2),
                       (200..<300).contains(got.response.statusCode) {
                        if segs[1] == "p.m3u8" {
                            let rawPlaylist = String(decoding: got.data, as: UTF8.self)
                            if Self.isValidPlaylist(rawPlaylist),
                               let text = try? rewriteAndStore(HLSAdFilter.apply(rawPlaylist, base: retryURL),
                                                                base: retryURL, token: segs[0],
                                                                activePort: activePort, route: fresh,
                                                                isRenditionPlaylist: Self.queryValue("rend", in: query) == "1") {
                                return reply(c, 200, "application/vnd.apple.mpegurl", Data(text.utf8), head: isHead)
                            }
                        } else if segs[1] == "s.ts" {
                            return reply(c, 200, "video/mp2t", Self.normalizeSegment(got.data, strip: fresh.strip), head: isHead)
                        } else {
                            let mime = got.response.mimeType ?? "application/octet-stream"
                            return reply(c, 200, mime, got.data, head: isHead)
                        }
                    }
                }
            }
            reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: isHead)
        }
    }

    private static let maxPlaylist = 8 << 20

    /// What the player is told: an upstream 4xx / 5xx as it is, so a dead address is recognised as one.
    static func status(_ e: Error) -> Int {
        guard let code = (e as? SegmentFeed.Status)?.code else { return 502 }
        // a redirect that was not followed
        return (300..<400).contains(code) ? 403 : (400..<600).contains(code) ? code : 502
    }

    /// Prefetching goes to the CDN directly: every host of the playlist is judged first.
    private func permitted(_ units: [PrefetchUnit], _ lan: Bool?) async -> Bool {
        if lan == nil { return true }
        var hosts = Set<String>()
        for u in units where hosts.insert(u.url.host ?? "").inserted {
            if (try? await LanPolicy.check(u.url.absoluteString, lan: lan)) == nil { return false }
        }
        return true
    }

    private func route(_ token: String) -> Route? {
        lock.lock(); defer { lock.unlock() }
        return routes[token]
    }

    // MARK: MP4 (Range → fixed chunks through the prefetch cache)

    /// A part of a resource whose length is not known here.
    struct Slice: Equatable { var from: Int; var to: Int? }

    /// nil = the whole resource, also for `bytes=0-` (FFmpeg probes every segment with it).
    static func slice(_ h: String?) -> Slice? {
        guard let h, h.lowercased().hasPrefix("bytes="), !h.contains(",") else { return nil }
        let p = h.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard p.count == 2, let from = Int(p[0]), from >= 0 else { return nil }
        if p[1].isEmpty { return from == 0 ? nil : Slice(from: from, to: nil) }
        guard let to = Int(p[1]), to >= from, to < Int.max else { return nil }
        return Slice(from: from, to: to)
    }

    static func parseRange(_ h: String?, length: Int) -> ClosedRange<Int>? {
        guard let h, h.lowercased().hasPrefix("bytes="), length > 0 else { return nil }
        let spec = h.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let p = spec.split(separator: "-", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
        guard p.count == 2 else { return nil }
        if p[0].isEmpty, let n = Int(p[1]) { return max(0, length - n)...(length - 1) }   // suffix
        guard let a = Int(p[0]), a < length else { return nil }
        let b = Int(p[1]).map { min($0, length - 1) } ?? (length - 1)
        return b >= a ? a...b : nil
    }

    static func chunks(covering r: ClosedRange<Int>, chunk: Int) -> ClosedRange<Int> { (r.lowerBound / chunk)...(r.upperBound / chunk) }

    private func mp4Length(_ token: String, _ url: URL, _ rt: Route) async throws -> Int {
        if let n = rt.length { return n }
        #if DEBUG
        if Self.fault == "probe" { throw URLError(.cannotConnectToHost) }
        #endif
        var r = URLRequest(url: url)
        for (k, v) in rt.headers { r.setValue(v, forHTTPHeaderField: k) }
        if r.value(forHTTPHeaderField: "User-Agent") == nil { r.setValue(SiteHTTP.userAgent, forHTTPHeaderField: "User-Agent") }
        r.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        // One retry: a single dropped probe would otherwise fail the whole item (-1008 "resource unavailable").
        var probe: (Data, URLResponse)?
        for attempt in 0..<2 where probe == nil {
            do { probe = try await data(for:r,route:rt) }
            catch { if attempt == 1 { throw error }; try? await Task.sleep(nanoseconds: 500_000_000) }
        }
        guard let h = probe?.1 as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(h.statusCode) else { throw SegmentFeed.Status(code: h.statusCode) }
        guard !Self.isNonMediaContentType(h.mimeType) else { throw URLError(.badServerResponse) }
        let total = (h.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last).flatMap { Int($0) }
            ?? (h.statusCode == 200 ? Int(h.expectedContentLength) : nil)
        guard let total, total > 0 else { throw URLError(.cannotParseResponse) }
        lock.lock(); routes[token]?.length = total;if rt.guardedNet != nil{routes[token]?.contentType=h.mimeType};lock.unlock()
        if let pf = rt.prefetcher {
            let chunk = rt.chunk
            let n = (total + chunk - 1) / chunk
            pf.setUnits((0..<n).map { i in
                let lo = i * chunk, hi = min(total, lo + chunk) - 1
                return PrefetchUnit(key: PrefetchStore.segmentKey(url) + "#c\(i)", url: url, range: lo...hi, start: Double(i), duration: 1)
            })
        }
        return total
    }

    private func serveMP4(_ c: NWConnection, token: String, url: URL, route rt: Route, range: String?, head: Bool) async {
        let total: Int
        do { total = try await mp4Length(token, url, rt) }
        catch { return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: head) }
        let partial = range != nil
        guard let want = partial ? Self.parseRange(range, length: total) : 0...(total - 1) else {
            let out = Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(total)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            return c.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
        }
        let chunk = rt.chunk
        let indices = Array(Self.chunks(covering: want, chunk: chunk))
        // Fetch the first chunk BEFORE committing a 206: an upstream failure becomes a clean 502 instead of
        // a 206 header followed by an error body / truncated body (AVPlayer: "Cannot Open" -11829/-11850).
        var first: Data?
        if !head {
            do {
                let d = try await mp4Chunk(token, url, rt, indices[0], total)
                let lo0 = indices[0] * chunk, hi0 = min(total, lo0 + chunk) - 1
                let a0 = max(want.lowerBound, lo0) - lo0, b0 = min(want.upperBound, hi0) - lo0
                guard a0 <= b0, b0 < d.count else { throw URLError(.badServerResponse) }
                first = d
            } catch {
                return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: head)
            }
        }
        var out = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\nContent-Type: \(route(token)?.contentType ?? "video/mp4")\r\nAccept-Ranges: bytes\r\n"
        out += "Content-Length: \(want.count)\r\n"
        if partial { out += "Content-Range: bytes \(want.lowerBound)-\(want.upperBound)/\(total)\r\n" }
        out += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        guard await send(c, Data(out.utf8)) else { return c.cancel() }
        if head { return finish(c) }
        var aborted = false
        for i in indices {
            let lo = i * chunk, hi = min(total, lo + chunk) - 1
            var data: Data
            if i == indices[0], let first { data = first }
            else {
                // Headers are out: abort cleanly so the player sees a broken transfer and re-requests the missing range.
                guard let d = try? await mp4Chunk(token, url, rt, i, total) else { aborted = true; break }
                data = d
            }
            // CENC: the pre-buffer keeps ciphertext; decrypt each chunk on its way out.
            if let plan = route(token)?.cenc { guard (try? plan.apply(&data, at: lo)) != nil else { aborted = true; break } }
            let a = max(want.lowerBound, lo) - lo, b = min(want.upperBound, hi) - lo
            guard a <= b, b < data.count else { aborted = true; break }
            if !(await send(c, data.subdata(in: a..<(b + 1)))) { return c.cancel() }   // player hung up (seek)
        }
        if aborted { c.forceCancel() } else { finish(c) }
    }

    /// One MP4 chunk: pre-buffer first, then up to two direct upstream retries (a single flaky CDN request
    /// or a prefetch unit marked failed must not kill playback).
    private func mp4Chunk(_ token: String, _ url: URL, _ rt: Route, _ i: Int, _ total: Int) async throws -> Data {
        let chunk = rt.chunk
        let lo = i * chunk, hi = min(total, lo + chunk) - 1
        #if DEBUG
        if Self.fault == "chunk", i >= 1 { throw URLError(.networkConnectionLost) }
        #endif
        let key = PrefetchStore.segmentKey(url) + "#c\(i)"
        let unit = PrefetchUnit(key: key, url: url, range: lo...hi, start: Double(i), duration: 1)
        var last: Error = URLError(.unknown)
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                if attempt == 0, let pf = route(token)?.prefetcher { return try await pf.data(for: key, fallback: unit) }
                return try await fetchRange(url, lo...hi, rt.headers,guardedRoute:rt)
            } catch {
                last = error
                if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000) }
            }
        }
        throw last
    }

    // MARK: TDLib (Range → TDLib download window → readFilePart)

    private func serveTD(_ c: NWConnection, _ td: TDStreamSession, range: String?, head: Bool) async {
        let total: Int
        do { total = try await td.totalLength() } catch { return reply(c, 502, "text/plain", Data(error.localizedDescription.utf8), head: head) }
        guard let want = range == nil ? 0...(total - 1) : Self.parseRange(range, length: total) else {
            let out = Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(total)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            return c.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
        }
        let partial = range != nil
        var out = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\nContent-Type: \(td.mime)\r\nAccept-Ranges: bytes\r\n"
        out += "Content-Length: \(want.count)\r\n"
        if partial { out += "Content-Range: bytes \(want.lowerBound)-\(want.upperBound)/\(total)\r\n" }
        out += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        guard await send(c, Data(out.utf8)) else { return c.cancel() }
        if head { return finish(c) }
        // AVPlayer hangs up on seek: stop waiting for the old offset so the download moves to the new one.
        let body = Task<Bool, Error> {
            var pos = want.lowerBound
            while pos <= want.upperBound, !Task.isCancelled {
                let n = min(td.chunk - pos % td.chunk, want.upperBound - pos + 1)   // chunk-aligned pieces
                let d = try await td.read(pos, n)
                guard !d.isEmpty else { return false }
                guard await self.send(c, d) else { return false }
                pos += d.count
            }
            return pos > want.upperBound
        }
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, done, err in
            if done || err != nil { body.cancel() }
        }
        let completed = (try? await body.value) ?? false
        if completed { finish(c) } else { c.forceCancel() }
    }

    /// Start offset of a `Content-Range: bytes <a>-<b>/<total>` header (nil if absent/malformed).
    static func contentRangeStart(_ header: String?) -> Int? {
        guard let header, header.lowercased().hasPrefix("bytes ") else { return nil }
        return Int(header.dropFirst(6).split(separator: "-").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "")
    }

    private func fetchRange(_ url: URL, _ rg: ClosedRange<Int>, _ headers: [String: String], guardedRoute: Route? = nil, direct: Bool = false) async throws -> Data {
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if r.value(forHTTPHeaderField: "User-Agent") == nil { r.setValue(SiteHTTP.userAgent, forHTTPHeaderField: "User-Agent") }
        r.setValue("bytes=\(rg.lowerBound)-\(rg.upperBound)", forHTTPHeaderField: "Range")
        let (d, resp):(Data,URLResponse)
        if let rt=guardedRoute{(d,resp)=try await data(for:r,route:rt)}else{(d,resp)=try await upstreamSession(direct: direct).data(for:r)}
        guard let h = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(h.statusCode) else { throw SegmentFeed.Status(code: h.statusCode) }
        if h.statusCode == 206 {
            // A resume is only valid if the CDN really continued at the requested offset;
            // a mismatched Content-Range spliced into the relay corrupts the segment.
            guard Self.contentRangeStart(h.value(forHTTPHeaderField: "Content-Range")) == rg.lowerBound else {
                stvDiag("range resume rejected: Content-Range=\(h.value(forHTTPHeaderField: "Content-Range") ?? "-") want start \(rg.lowerBound)")
                throw URLError(.networkConnectionLost)
            }
            return d.count > rg.count ? Data(d.prefix(rg.count)) : d
        }
        // Server ignored Range and sent the whole resource: cut the window out, but a body
        // shorter than the window start is not a resume at all.
        guard d.count > rg.lowerBound else { throw URLError(.networkConnectionLost) }
        return d.count > rg.count ? d.subdata(in: rg.lowerBound..<min(d.count, rg.upperBound + 1)) : d
    }

    private func send(_ c: NWConnection, _ d: Data) async -> Bool {
        await withCheckedContinuation { cont in
            c.send(content: d, completion: .contentProcessed { err in cont.resume(returning: err == nil) })
        }
    }

    /// Graceful TCP half-close (FIN) so loopback clients (AVPlayer / FFmpeg) drain the full response buffer
    /// instead of hitting TCP RST (`ECONNRESET` / truncated body -> MPV -17 / AVPlayer -1005).
    private func finish(_ c: NWConnection) {
        c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            c.cancel()
        })
    }

    /// Fetches playlist / AES-128 key with bounded retries on transient TLS/network drops.
    private func fetchWithRetry(_ request: URLRequest, session: URLSession, limit: Int, lan: Bool?, attempts: Int) async throws -> (data: Data, response: HTTPURLResponse) {
        var last: Error = URLError(.unknown)
        for attempt in 0..<max(1, attempts) {
            do {
                return try await SegmentFeed.fetch(request, session: session, limit: limit, lan: lan)
            } catch {
                last = error
                if let st = error as? SegmentFeed.Status, st.code < 500 { throw error }
                if attempt + 1 < attempts {
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 250_000_000)
                }
            }
        }
        throw last
    }

    private func warmControlResource(_ url: URL, token: String, headers: [String: String], lan: Bool?) async {
        let key = url.absoluteString
        let existingTask: Task<(mime: String, data: Data)?, Never>?
        lock.lock()
        if routes[token]?.resources[key] != nil {
            lock.unlock()
            return
        }
        if let t = routes[token]?.inFlightResources[key] {
            existingTask = t
            lock.unlock()
            _ = await t.value
            return
        }
        let isDirect = routes[token]?.direct ?? false
        let task = Task<(mime: String, data: Data)?, Never>(priority: .userInitiated) { [weak self] in
            guard let self else { return nil }
            guard (try? await LanPolicy.check(key, lan: lan)) != nil else { return nil }
            let req = Self.request(url, headers)
            guard let got = try? await self.fetchWithRetry(req, session: self.upstreamControlSession(direct: isDirect), limit: 256 << 10, lan: lan, attempts: 3),
                  got.data.count <= (256 << 10) else { return nil }
            let mime = got.response.mimeType ?? "application/octet-stream"
            let entry = (mime: mime, data: got.data)
            self.lock.lock()
            if var cur = self.routes[token] {
                if cur.resources.count < 16 { cur.resources[key] = entry }
                cur.inFlightResources.removeValue(forKey: key)
                self.routes[token] = cur
            }
            self.lock.unlock()
            return entry
        }
        routes[token]?.inFlightResources[key] = task
        existingTask = task
        lock.unlock()
        if let existingTask, await existingTask.value == nil {
            lock.lock()
            routes[token]?.inFlightResources.removeValue(forKey: key)
            lock.unlock()
        }
    }

    private static func firstKeyURL(in playlist: String, base: URL) -> URL? {
        for raw in playlist.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.uppercased().hasPrefix("#EXT-X-KEY"),
               !line.uppercased().contains("METHOD=NONE"),
               let m = HTML.groups("URI\\s*=\\s*\"([^\"]+)\"", line),
               let u = URL(string: m[1], relativeTo: base)?.absoluteURL,
               u.scheme == "https" || u.scheme == "http" {
                return u
            }
        }
        return nil
    }

    private enum RelayOutcome {
        case completed(truncated: Bool)
        case replied
        case clientCancelled
    }

    /// The upstream head did not arrive within the watchdog window: retry on a fresh connection
    /// instead of waiting out the session idle timeout on a stuck CDN socket.
    private struct HeadWatchdogTimeout: Error {}

    /// No body byte for the stall window: resume via Range on a fresh connection.
    private struct StallTimeout: Error {}

    private static func bytesWithStallTimeout(_ feed: SegmentFeed, from offset: Int, stall: TimeInterval) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await feed.bytes(from: offset) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(stall * 1_000_000_000))
                throw StallTimeout()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw URLError(.badServerResponse) }
            return first
        }
    }

    /// `feed.head()` raced against `timeout` (nil: no watchdog, the session timeout applies).
    private func head(_ feed: SegmentFeed, timeout: TimeInterval?) async throws -> HTTPURLResponse {
        guard let timeout else { return try await feed.head() }
        return try await withThrowingTaskGroup(of: HTTPURLResponse.self) { group in
            group.addTask { try await feed.head() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw HeadWatchdogTimeout()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw URLError(.badServerResponse) }
            return first
        }
    }

    private enum HeadRace {
        case success(SegmentFeed, HTTPURLResponse)
        case failure(SegmentFeed, Int?)
        case hedgeDue
        case deadline
    }
    private struct ParallelSliceRefused: Error { let status: Int }

    /// Head with hedge (1.0.52b): if the first head has not landed within
    /// `hedgeDelay` (or fails fast), open a second parallel connection and
    /// take whichever head arrives first. The original is not cancelled
    /// up front; the loser is cancelled once a winner exists, and a loser
    /// 403 is never recorded as an auth failure (only a both-failed throw
    /// reaches the caller's auth recording). Caller has beginRead(first);
    /// the helper begin/endReads the hedge and endReads a losing `first`.
    private func headHedged(_ first: SegmentFeed,
                            hedgeOpen: (@Sendable () -> SegmentFeed?)?,
                            hedgeDelay: TimeInterval,
                            deadline: TimeInterval) async throws -> (feed: SegmentFeed, resp: HTTPURLResponse) {
        // Boxed so the task-group closure can record the hedge/failures
        // without captured-var mutation diagnostics.
        final class RaceBox: @unchecked Sendable {
            var hedge: SegmentFeed?
            var failures: [(SegmentFeed, Int?)] = []
        }
        let box = RaceBox()
        func headTask(_ f: SegmentFeed) -> @Sendable () async -> HeadRace {
            { do { return .success(f, try await f.head()) }
              catch { return .failure(f, (error as? SegmentFeed.Status)?.code) } }
        }
        let winner: (SegmentFeed, HTTPURLResponse)? = await withTaskGroup(of: HeadRace.self, returning: (SegmentFeed, HTTPURLResponse)?.self) { group in
            group.addTask(operation: headTask(first))
            if hedgeOpen != nil {
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(max(0.1, hedgeDelay) * 1_000_000_000))
                    return .hedgeDue
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0.5, deadline) * 1_000_000_000))
                return .deadline
            }
            var pendingHeads = 1
            while let r = await group.next() {
                if Task.isCancelled { group.cancelAll(); return nil }
                switch r {
                case .success(let f, let resp):
                    group.cancelAll()
                    return (f, resp)
                case .failure(let f, let code):
                    box.failures.append((f, code))
                    pendingHeads -= 1
                    if box.hedge == nil, pendingHeads == 0, let h = hedgeOpen?() {
                        box.hedge = h
                        h.beginRead()
                        pendingHeads += 1
                        group.addTask(operation: headTask(h))
                    } else if pendingHeads == 0 {
                        group.cancelAll()
                        return nil
                    }
                case .hedgeDue:
                    if box.hedge == nil, box.failures.isEmpty, let h = hedgeOpen?() {
                        box.hedge = h
                        h.beginRead()
                        pendingHeads += 1
                        group.addTask(operation: headTask(h))
                        stvDiag("relay head hedge opened after \(String(format: "%.1f", hedgeDelay))s")
                    }
                case .deadline:
                    group.cancelAll()
                    return nil
                }
            }
            return nil
        }
        if let winner {
            let loser = winner.0 === first ? box.hedge : first
            if let loser { loser.endRead(); loser.cancel() }
            return winner
        }
        if let hedge = box.hedge { hedge.endRead(); hedge.cancel() }
        if Task.isCancelled { throw CancellationError() }
        if let code = box.failures.last?.1 { throw SegmentFeed.Status(code: code) }
        if !box.failures.isEmpty { throw URLError(.networkConnectionLost) }
        throw HeadWatchdogTimeout()
    }

    /// Passes a segment through while it downloads. Retries transient TLS/network drops before the first byte,
    /// cancels upstream work promptly when the player closes its loopback socket on seek,
    /// and resumes truncated mid-body transfers via HTTP Range so AVPlayer never receives a cut AES-128 `.ts`.
    /// `own`: nobody else reads this download, it ends with the player's request.
    private func relay(_ c: NWConnection, _ first: SegmentFeed?, slice: Slice? = nil, type: String = "video/mp2t",
                       own: Bool = false, head isHead: Bool = false, resume: (url: URL, headers: [String: String], lan: Bool?, direct: Bool)? = nil,
                       onHeadFail: (@Sendable (SegmentFeed) -> Void)? = nil, onClientAbort: (@Sendable (SegmentFeed) -> Void)? = nil,
                       onRelayEnd: (@Sendable () -> Void)? = nil, onFirstByte: (@Sendable () -> Void)? = nil,
                       headTimeout: TimeInterval? = nil, token: String? = nil, segmentDuration: Double = 0,
                       claimTrickleCancel: (@Sendable () -> Bool)? = nil,
                       onTailFeed: (@Sendable (SegmentFeed?) -> Void)? = nil,
                       onPartial: (@Sendable (Data, Int) -> Void)? = nil,
                       onComplete: (@Sendable (Data, String?) -> Void)? = nil,
                       initialPartial: (data: Data, expected: Int)? = nil,
                       hedgeOpen: (@Sendable () -> SegmentFeed?)? = nil,
                       upstream: URL? = nil,
                       retry: @escaping @Sendable () -> SegmentFeed?) async {
        let body = Task<RelayOutcome, Never> {
            var feed = first
            var reading = false
            var clientHungUp = false
            var firstByteSent = false
            let relayStart = Date()
            // Head deadline counts from the first feed's creation (1.0.45): a
            // commit-immediately feed may already be seconds old when the
            // player asks, and that age is part of the head wait.
            let firstFeedAge = first?.age ?? 0
            defer {
                onRelayEnd?()
                if reading, let feed {
                    feed.endRead()
                    if own { feed.cancel() }
                    else if clientHungUp || Task.isCancelled { onClientAbort?(feed) }
                }
            }
            var resp: HTTPURLResponse?
            var known = -1
            var skip = 0, left = Int.max
            var offset = 0
            var dropped = false
            // Contiguous segment prefix assembled for partial retention /
            // cache-on-complete (1.0.45). Only whole-segment relays retain;
            // a mid-segment slice is not a prefix. Capped so a huge segment
            // is not held twice in memory.
            var assembled = Data()
            let retainCap = 32 << 20
            func retainWanted() -> Bool {
                (slice == nil || slice?.from == 0) && known > 0 && known <= retainCap
            }
            if let initialPartial {
                // Retained partial from a dropped relay: send the prefix we
                // already have and Range-resume the tail — never re-download
                // bytes already received (1.0.45).
                known = initialPartial.expected
                assembled = initialPartial.data
                let head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(known)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                guard await self.send(c, Data(head.utf8)) else {
                    clientHungUp = true
                    return .clientCancelled
                }
                if isHead { return .completed(truncated: false) }
                guard await self.send(c, initialPartial.data) else {
                    clientHungUp = true
                    return .clientCancelled
                }
                offset = initialPartial.data.count
                firstByteSent = true
                onFirstByte?()
                dropped = true
                stvDiag("relay partial resume prefix=\(offset)/\(known)")
            } else {
                guard feed != nil else {
                    self.reply(c, 502, "text/plain", Data(), head: isHead)
                    return .replied
                }
                // Head watchdog (1.0.45): first window widened to 9 s, ONE
                // retry, total deadline from feed creation. The old
                // 5 s + 8 s + remainder ladder cancelled merely-slow heads
                // and each cancel restarted the queue on the same CDN.
                var attempt = 0
                var refreshedHeadRetries = 0
                while attempt < RelayPacing.maxHeadAttempts {
                    guard let current = feed else { break }
                    if Task.isCancelled {
                        if own { current.cancel() } else { onClientAbort?(current) }
                        return .clientCancelled
                    }
                    current.beginRead()
                    reading = true
                    let elapsed = firstFeedAge + Date().timeIntervalSince(relayStart)
                    let watchdog: TimeInterval? = headTimeout.map { base in
                        let window = attempt == 0 ? base : RelayPacing.headDeadlineSeconds
                        return max(0.5, min(window, RelayPacing.headDeadlineSeconds - elapsed))
                    }
                    do {
                        let got = try await self.headHedged(
                            current, hedgeOpen: attempt == 0 ? hedgeOpen : nil,
                            hedgeDelay: RelayPacing.headHedgeDelaySeconds,
                            deadline: watchdog ?? RelayPacing.headDeadlineSeconds)
                        resp = got.resp
                        if got.feed !== current {
                            // Hedge won: drop the original from the registry
                            // (its 403/timeout is not an auth failure).
                            onHeadFail?(current)
                            feed = got.feed
                        }
                        self.noteSegmentSuccess(token: token, url: upstream ?? resume?.url,
                                                statusCode: got.resp.statusCode,
                                                isRangeResume: slice != nil && got.resp.statusCode == 206)
                        stvDiag("relay head attempt=\(attempt) wait=\(String(format: "%.2f", got.feed.headWait ?? -1))s hedged=\(got.feed !== current)")
                        break
                    } catch {
                        current.endRead()
                        reading = false
                        if Task.isCancelled || current.wasSeekCancelled {
                            if own { current.cancel() } else { onClientAbort?(current) }
                            return .clientCancelled
                        }
                        if error is HeadWatchdogTimeout {
                            stvDiag("relay head watchdog attempt=\(attempt) timeout=\(watchdog ?? -1)s progress=\(current.progress.received)/\(current.progress.expected)")
                            current.cancel()
                        }
                        onHeadFail?(current)
                        if let st = error as? SegmentFeed.Status, let token {
                            self.recordSegmentAuthFailure(token: token, code: st.code)
                        }
                        // Transparent token refresh (1.0.66): an auth
                        // failure before any byte reached AVPlayer —
                        // hold the loopback connection, re-resolve the
                        // stream in place, retry this segment with the
                        // fresh URL. Replying the 403 is what failed
                        // the item (-1102) and, via reopen, killed PiP.
                        let authCode = (error as? SegmentFeed.Status)?.code ?? 0
                        if refreshedHeadRetries < 2, [401, 403, 404, 410].contains(authCode),
                           let token, let upstream = upstream ?? resume?.url,
                           await self.refreshRoute(token),
                           let freshURL = self.refreshedSegmentURL(token, upstream: upstream),
                           let rt = self.route(token) {
                            if Task.isCancelled { return .clientCancelled }
                            feed = SegmentFeed(
                                session: self.upstreamSession(direct: rt.direct),
                                request: Self.request(freshURL, rt.headers),
                                lan: resume?.lan)
                            stvDiag("relay head refreshed retry code=\(authCode)")
                            // 1.0.70: refreshed retry must not consume
                            // a head attempt — with maxHeadAttempts=2
                            // a timeout then 403+refresh exhausted the
                            // loop and replied 502 (-1005) despite the
                            // fresh token being ready.
                            refreshedHeadRetries += 1
                            continue
                        }
                        let retriable = error is HeadWatchdogTimeout
                            || !(error is SegmentFeed.Status) || ((error as? SegmentFeed.Status)?.code ?? 0) >= 500
                        guard attempt + 1 < RelayPacing.maxHeadAttempts, retriable else {
                            self.reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: isHead)
                            return .replied
                        }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        if Task.isCancelled { return .clientCancelled }
                        guard let again = retry(), again !== current else {
                            self.reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: isHead)
                            return .replied
                        }
                        feed = again
                        attempt += 1
                    }
                }
                guard let resp else {
                    self.reply(c, 502, "text/plain", Data(), head: isHead)
                    return .replied
                }
                known = resp.expectedContentLength > 0 && resp.value(forHTTPHeaderField: "Content-Encoding") == nil ? Int(resp.expectedContentLength) : -1
                let mime = resp.mimeType.flatMap { $0.hasPrefix("video/") || $0.hasPrefix("audio/") ? $0 : nil }
                var head: String
                if slice != nil, resp.statusCode == 206 {
                    head = "HTTP/1.1 206 Partial Content\r\nContent-Type: \(mime ?? type)\r\nAccept-Ranges: bytes\r\n"
                    if let range = resp.value(forHTTPHeaderField: "Content-Range") { head += "Content-Range: \(range)\r\n" }
                    else if let slice { head += "Content-Range: bytes \(slice.from)-\(slice.to.map(String.init) ?? "*")/*\r\n" }
                    if known > 0 { head += "Content-Length: \(known)\r\n" }
                } else if let slice {
                    let end: Int? = known > 0 ? min(slice.to ?? known - 1, known - 1) : slice.to
                    if let end {
                        guard slice.from <= end else {
                            self.reply(c, 416, "text/plain", Data(), head: isHead)
                            return .replied
                        }
                        left = end - slice.from + 1
                    }
                    skip = slice.from
                    head = "HTTP/1.1 206 Partial Content\r\nContent-Type: \(mime ?? type)\r\nAccept-Ranges: bytes\r\nContent-Range: bytes \(slice.from)-\(end.map(String.init) ?? "*")/\(known > 0 ? String(known) : "*")\r\n"
                    if left != Int.max { head += "Content-Length: \(left)\r\n" }
                } else {
                    head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\n"
                    if known > 0 { head += "Content-Length: \(known)\r\n" }
                }
                head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
                guard await self.send(c, Data(head.utf8)) else {
                    clientHungUp = true
                    return .clientCancelled
                }
                if isHead { return .completed(truncated: false) }
            }
            // Shared trickle-cancel budget: prefetcher pool when available,
            // else a proxy-level pool keyed by segment — either way it is
            // NOT reset across relays (1.0.45).
            func claimTrickle() -> Bool {
                if let claimTrickleCancel { return claimTrickleCancel() }
                let key = "\(token ?? "-")|\(resume.map { "\($0.url.host ?? "")\($0.url.path)" } ?? "-")"
                return self.claimLocalTrickleCancel(key: key)
            }
            let requiredRate = RelayPacing.requiredBytesPerSecond(
                segmentBytes: Int64(known), segmentDuration: segmentDuration)
            var trickleExhausted = false
            if !dropped, let feed {
                var tracker = RelayPacing.RecentRateTracker()
                while left > 0 {
                    if Task.isCancelled { return .clientCancelled }
                    let chunk: Data
                    do {
                        chunk = try await Self.bytesWithStallTimeout(feed, from: offset, stall: RelayPacing.bodyStallSeconds)
                    } catch is CancellationError {
                        return .clientCancelled
                    } catch {
                        if error is StallTimeout {
                            stvDiag("relay body stall \(Int(RelayPacing.bodyStallSeconds))s at offset=\(offset)/\(known) lastByteAge=\(String(format: "%.1f", feed.lastByteAge ?? -1))")
                            feed.cancel()
                            onHeadFail?(feed)
                        }
                        dropped = true
                        break
                    }
                    if chunk.isEmpty { break }
                    offset += chunk.count
                    if retainWanted(), assembled.count < known {
                        assembled.append(chunk.prefix(known - assembled.count))
                    }
                    var out = chunk
                    if skip > 0 {
                        let n = min(skip, out.count)
                        skip -= n
                        out = Data(out.dropFirst(n))
                        if out.isEmpty { continue }
                    }
                    if out.count > left { out = Data(out.prefix(left)) }
                    left -= out.count
                    guard await self.send(c, out) else {
                        clientHungUp = true
                        return .clientCancelled
                    }
                    if !firstByteSent, !out.isEmpty {
                        firstByteSent = true
                        onFirstByte?()
                        stvDiag("relay first byte attempt-elapsed=\(String(format: "%.2f", Date().timeIntervalSince(relayStart)))s")
                    }
                    // Trickle (1.0.45): recent rate, not cumulative average.
                    // Budget spent => let this download finish; truncating
                    // the relay forced a full restart loop.
                    if !trickleExhausted, feed.firstByteAge != nil,
                       let recent = tracker.record(received: feed.progress.received),
                       RelayPacing.isTrickleRecent(received: feed.progress.received,
                                                   expected: Int64(known),
                                                   recentBytes: recent.bytes, recentElapsed: recent.elapsed,
                                                   requiredBytesPerSecond: requiredRate) {
                        stvDiag("relay trickle received=\(feed.progress.received)/\(known) recent=\(recent.bytes)B/\(String(format: "%.1f", recent.elapsed))s")
                        if claimTrickle() {
                            feed.cancel()
                            onHeadFail?(feed)
                            dropped = true
                            break
                        }
                        trickleExhausted = true
                        stvDiag("relay trickle budget spent: letting download finish")
                    }
                }
                if feed.wasSeekCancelled { return .clientCancelled }
                if dropped, retainWanted(), !assembled.isEmpty, assembled.count < known {
                    onPartial?(assembled, known)
                }
            }
            // Range tail-resume on a fresh connection, registered with the
            // prefetcher so its bytes count as watchdog progress and the
            // pump/gate treat the segment as actively recovering (1.0.45).
            if dropped, !Task.isCancelled, skip == 0, let resume, known > 0, offset < known, left > 0 {
                let resumeBase = (slice != nil && resp?.statusCode == 206) ? (slice?.from ?? 0) : 0
                // Range-parallel remainder (1.0.52b): prefix already went
                // single-stream (first frame); the remainder is fetched in
                // parallel slices ONLY on a host where 206 + token reuse
                // were observed. Any slice refused (403/429/200) disables
                // the host and falls through to single-stream tail-resume
                // from the current offset — prefix/sent parts are kept and
                // no auth failure is recorded for a slice refusal.
                if resumeBase == 0, left >= known - offset,
                   self.rangeParallelAllowed(token: token, url: resume.url,
                                             knownBytes: known, prefixBytes: offset) {
                    let slices = RangeParallelPolicy.slices(total: known, prefix: offset)
                    if slices.count > 1 {
                        stvDiag("range-parallel remainder slices=\(slices.count) prefix=\(offset)/\(known)")
                        var partFeeds: [SegmentFeed] = []
                        var partTasks: [Task<Data, Error>] = []
                        for range in slices {
                            // 1.0.74: resume.url can carry the dead token
                            // from before a refresh; use the mapped fresh
                            // URL and current route headers.
                            let sliceURL = token.flatMap { self.refreshedSegmentURL($0, upstream: resume.url) } ?? resume.url
                            let sliceHeaders = token.flatMap { self.route($0)?.headers } ?? resume.headers
                            var req = Self.request(sliceURL, sliceHeaders)
                            req.timeoutInterval = 8
                            req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
                            let partFeed = SegmentFeed(session: self.upstreamSession(direct: resume.direct),
                                                       request: req, lan: resume.lan, priority: 0.9)
                            partFeeds.append(partFeed)
                            let expectedStart = range.lowerBound
                            partTasks.append(Task<Data, Error> {
                                let partResp = try await self.head(partFeed, timeout: RelayPacing.tailHeadWindowSeconds)
                                guard partResp.statusCode == 206,
                                      Self.contentRangeStart(partResp.value(forHTTPHeaderField: "Content-Range")) == expectedStart else {
                                    partFeed.cancel()
                                    throw ParallelSliceRefused(status: partResp.statusCode)
                                }
                                return try await partFeed.data()
                            })
                        }
                        onTailFeed?(partFeeds.first)
                        var parallelOK = true
                        for (idx, task) in partTasks.enumerated() {
                            do {
                                let data = try await task.value
                                guard data.count == slices[idx].count else {
                                    throw ParallelSliceRefused(status: 0)
                                }
                                guard await self.send(c, data) else {
                                    clientHungUp = true
                                    partFeeds.forEach { $0.cancel() }
                                    onTailFeed?(nil)
                                    return .clientCancelled
                                }
                                offset += data.count
                                left -= data.count
                                if retainWanted(), assembled.count < known {
                                    assembled.append(data.prefix(known - assembled.count))
                                }
                                if !firstByteSent {
                                    firstByteSent = true
                                    onFirstByte?()
                                }
                            } catch {
                                parallelOK = false
                                partFeeds.forEach { $0.cancel() }
                                if let refused = error as? ParallelSliceRefused,
                                   RangeParallelPolicy.disablesHost(statusCode: refused.status) {
                                    self.disableRangeParallel(token: token, url: resume.url, statusCode: refused.status)
                                } else if let st = error as? SegmentFeed.Status,
                                          RangeParallelPolicy.disablesHost(statusCode: st.code) {
                                    self.disableRangeParallel(token: token, url: resume.url, statusCode: st.code)
                                }
                                stvDiag("range-parallel fallback at offset=\(offset)/\(known) err=\(error.localizedDescription)")
                                break
                            }
                            if Task.isCancelled {
                                partFeeds.forEach { $0.cancel() }
                                onTailFeed?(nil)
                                return .clientCancelled
                            }
                        }
                        onTailFeed?(nil)
                        if parallelOK, offset >= known { dropped = false }
                    }
                }
                var resumeAttempts = 0
                var tailRefreshes = 0
                while offset < known, left > 0, resumeAttempts < 6, !Task.isCancelled {
                    resumeAttempts += 1
                    try? await Task.sleep(nanoseconds: UInt64(resumeAttempts) * 250_000_000)
                    if Task.isCancelled { return .clientCancelled }
                    let rangeStart = resumeBase + offset
                    let wantEnd = resumeBase + min(known - 1, offset + left - 1)
                    guard wantEnd >= rangeStart else { break }
                    // 1.0.74: mapped fresh URL + current headers (see above).
                    let tailURL = token.flatMap { self.refreshedSegmentURL($0, upstream: resume.url) } ?? resume.url
                    let tailHeaders = token.flatMap { self.route($0)?.headers } ?? resume.headers
                    var req = Self.request(tailURL, tailHeaders)
                    req.timeoutInterval = 8
                    req.setValue("bytes=\(rangeStart)-\(wantEnd)", forHTTPHeaderField: "Range")
                    var tailFeed = SegmentFeed(session: self.upstreamSession(direct: resume.direct),
                                               request: req, keep: false, lan: resume.lan, priority: 1.0)
                    onTailFeed?(tailFeed)
                    tailFeed.beginRead()
                    defer {
                        tailFeed.endRead()
                        onTailFeed?(nil)
                    }
                    let tailResp: HTTPURLResponse
                    do {
                        // Tail head hedge, tightened window (1.0.52b): was
                        // 9 s serial per attempt, up to 4 attempts.
                        let tailReq = req
                        let got = try await self.headHedged(
                            tailFeed,
                            hedgeOpen: { SegmentFeed(session: self.upstreamSession(direct: resume.direct),
                                                     request: tailReq, keep: false, lan: resume.lan, priority: 1.0) },
                            hedgeDelay: 1.2,
                            deadline: RelayPacing.tailHeadWindowSeconds)
                        tailResp = got.resp
                        tailFeed = got.feed
                        onTailFeed?(tailFeed)
                        self.noteSegmentSuccess(token: token, url: resume.url,
                                                statusCode: tailResp.statusCode,
                                                isRangeResume: tailResp.statusCode == 206)
                    } catch {
                        if let st = error as? SegmentFeed.Status, let token {
                            self.recordSegmentAuthFailure(token: token, code: st.code)
                            // 1.0.74: tail resume never refreshed; it
                            // retried the dead-token URL until attempts
                            // ran out and the segment truncated.
                            if [401, 403, 404, 410].contains(st.code), tailRefreshes < 2 {
                                tailRefreshes += 1
                                _ = await self.refreshRoute(token)
                            }
                        }
                        tailFeed.cancel()
                        continue
                    }
                    var tailSkip = 0
                    if tailResp.statusCode == 206 {
                        guard Self.contentRangeStart(tailResp.value(forHTTPHeaderField: "Content-Range")) == rangeStart else {
                            stvDiag("range resume rejected: Content-Range=\(tailResp.value(forHTTPHeaderField: "Content-Range") ?? "-") want start \(rangeStart)")
                            tailFeed.cancel()
                            continue
                        }
                    } else {
                        tailSkip = rangeStart
                    }
                    var tailOffset = 0
                    var tailDropped = false
                    var tracker = RelayPacing.RecentRateTracker()
                    while left > 0, offset < known {
                        if Task.isCancelled { tailFeed.cancel(); return .clientCancelled }
                        let chunk: Data
                        do {
                            chunk = try await Self.bytesWithStallTimeout(tailFeed, from: tailOffset, stall: RelayPacing.bodyStallSeconds)
                        } catch is CancellationError {
                            tailFeed.cancel()
                            return .clientCancelled
                        } catch {
                            tailDropped = true
                            break
                        }
                        if chunk.isEmpty { break }
                        tailOffset += chunk.count
                        var out = chunk
                        if tailSkip > 0 {
                            let n = min(tailSkip, out.count)
                            tailSkip -= n
                            out = Data(out.dropFirst(n))
                            if out.isEmpty { continue }
                        }
                        if out.count > left { out = Data(out.prefix(left)) }
                        if out.count > known - offset { out = Data(out.prefix(known - offset)) }
                        guard await self.send(c, out) else {
                            clientHungUp = true
                            tailFeed.cancel()
                            return .clientCancelled
                        }
                        offset += out.count
                        left -= out.count
                        if retainWanted(), assembled.count < known {
                            assembled.append(out.prefix(known - assembled.count))
                        }
                        if !trickleExhausted, tailFeed.firstByteAge != nil,
                           let recent = tracker.record(received: tailFeed.progress.received),
                           RelayPacing.isTrickleRecent(received: tailFeed.progress.received,
                                                       expected: Int64(wantEnd - rangeStart + 1),
                                                       recentBytes: recent.bytes, recentElapsed: recent.elapsed,
                                                       requiredBytesPerSecond: requiredRate) {
                            stvDiag("relay resume trickle received=\(tailFeed.progress.received) recent=\(recent.bytes)B/\(String(format: "%.1f", recent.elapsed))s")
                            if claimTrickle() {
                                tailDropped = true
                                break
                            }
                            // Budget spent: let the tail finish (1.0.45).
                            trickleExhausted = true
                            stvDiag("relay resume trickle budget spent: letting tail finish")
                        }
                    }
                    tailFeed.cancel()
                    if offset >= known || left <= 0 { dropped = false; break }
                    if retainWanted(), !assembled.isEmpty, assembled.count < known {
                        onPartial?(assembled, known)
                    }
                    if !tailDropped && tailOffset == 0 { break }
                }
                if offset >= known || left <= 0 { dropped = false }
            }
            if known > 0, offset >= known, retainWanted(), assembled.count == known {
                onComplete?(assembled, resp?.mimeType)
            }
            let truncated = dropped && left > 0 && (known <= 0 || offset < known)
            return .completed(truncated: truncated)
        }
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, done, err in
            if done || err != nil { body.cancel() }
        }
        switch await body.value {
        case .replied: break
        case .clientCancelled: c.cancel()
        case .completed(let truncated):
            if truncated { c.forceCancel() } else { finish(c) }
        }
    }

    private func reply(_ c: NWConnection, _ status: Int, _ type: String, _ body: Data, head: Bool = false, extraHeaders: [String] = []) {
        let reason = [200: "OK", 206: "Partial Content", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 410: "Gone",
                      416: "Range Not Satisfiable", 502: "Bad Gateway"][status] ?? "Error"
        var headText = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nAccept-Ranges: bytes\r\n"
        for h in extraHeaders { headText += "\(h)\r\n" }
        headText += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(headText.utf8)
        if !head { out.append(body) }
        c.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }

    // MARK: Synthetic subtitle master (PiP subtitles, 1.0.57)

    /// Master playlist wrapping the existing route playlist plus one
    /// `EXT-X-MEDIA TYPE=SUBTITLES` rendition per external subtitle, so
    /// AVPlayer gets a legible group it can render inside PiP (the
    /// host-drawn external subtitles never enter the window). The
    /// variant still points at the plain `p.m3u8` route, so segment
    /// prefetch / urgent gate / token handling are exactly as before;
    /// only AVPlayer is handed this URL, MPV keeps the plain route.
    /// Fallbacks keep playback on the original route: a playlist that
    /// already carries subtitle renditions is served unchanged, and a
    /// guarded (Legado) route never synthesizes.
    private func serveSyntheticMaster(_ c: NWConnection, token: String, query: String?, head: Bool) async {
        guard let rt = route(token) else { return reply(c, 404, "text/plain", Data(), head: head) }
        let activePort: UInt16 = locked { port != 0 ? port : preferredPort }
        let subs: [HGSubtitle] = rt.pipSubtitles
        // Resolve the root playlist text + the variant URI that serves it.
        let text: String
        let base: URL
        let variantURI: String
        if let inlineID = Self.queryValue("d", in: query) {
            guard let entry = rt.inlineSubPlaylists[inlineID] else {
                return reply(c, 404, "text/plain", Data(), head: head)
            }
            if let root = rt.rootUpstream {
                do { try await LanPolicy.check(root, lan: rt.lan) }
                catch { return reply(c, 403, "text/plain", Data(error.localizedDescription.utf8), head: head) }
            }
            text = entry.isSubtitle ? entry.text : HLSAdFilter.apply(entry.text, base: entry.base)
            base = entry.base
            variantURI = "http://\(Self.lanHost()):\(activePort)/\(token)/p.m3u8?d=\(inlineID)" + (Self.queryValue("start", in: query).map { "&start=\($0)" } ?? "")
        } else if let encoded = Self.queryValue("u", in: query),
                  let upstream = Self.unb64(encoded),
                  let url = URL(string: upstream),
                  url.scheme == "https" || url.scheme == "http" {
            do { try await LanPolicy.check(upstream, lan: rt.lan) }
            catch { return reply(c, 403, "text/plain", Data(error.localizedDescription.utf8), head: head) }
            variantURI = "http://\(Self.lanHost()):\(activePort)/\(token)/p.m3u8?u=\(encoded)" + (Self.queryValue("start", in: query).map { "&start=\($0)" } ?? "")
            if let inline = rt.inlineManifest, rt.rootUpstream == upstream {
                guard Self.isValidPlaylist(inline) else {
                    return reply(c, 502, "text/plain", Data("upstream did not return a valid HLS playlist".utf8), head: head)
                }
                text = HLSAdFilter.apply(inline, base: url)
                base = url
            } else {
                var req = Self.request(url, rt.headers)
                req.timeoutInterval = 15
                do {
                    let got = try await fetchWithRetry(req, session: upstreamControlSession(direct: rt.direct),
                                                       limit: Self.maxPlaylist, lan: rt.lan, attempts: 3)
                    let status: Int = got.response.statusCode
                    guard (200..<300).contains(status) else { throw SegmentFeed.Status(code: status) }
                    var payload: Data = got.data
                    if Self.isPNG(payload) {
                        payload = Self.unwrapRoUdPNG(payload, maxBytes: Self.maxPlaylist)
                        lock.lock(); routes[token]?.unwrapPNG = true; lock.unlock()
                    }
                    let raw: String = String(decoding: payload, as: UTF8.self)
                    guard Self.isValidPlaylist(raw) else {
                        return reply(c, 502, "text/plain", Data("upstream did not return a valid HLS playlist".utf8), head: head)
                    }
                    let final: URL = got.response.url ?? url
                    // The variant request follows immediately; let it reuse
                    // this fetch instead of hitting the CDN playlist twice.
                    lock.lock()
                    routes[token]?.rootPlaylistCache = (upstream: upstream, data: payload, base: final, at: Date())
                    lock.unlock()
                    text = rt.guardedNet != nil ? raw : HLSAdFilter.apply(raw, base: final)
                    base = final
                } catch {
                    return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: head)
                }
            }
        } else {
            return reply(c, 404, "text/plain", Data(), head: head)
        }
        let upper: String = text.uppercased()
        let mediaLines: [String] = Self.syntheticSubtitleMediaLines(token: token, port: activePort, subs: subs)
        // Already has subtitle renditions (or nothing to synthesize, or a
        // guarded route): serve the original playlist exactly as p.m3u8
        // would — embedded route already works in PiP, and synthesis must
        // never break playback.
        if subs.isEmpty || rt.guardedNet != nil || upper.contains("TYPE=SUBTITLES") {
            do {
                let served: String = try rewriteAndStore(text, base: base, token: token, activePort: activePort, route: rt)
                return reply(c, 200, "application/vnd.apple.mpegurl", Data(served.utf8), head: head)
            } catch {
                return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: head)
            }
        }
        if upper.contains("#EXT-X-STREAM-INF") {
            // Upstream master without subtitles: inject the renditions
            // into the rewritten master and claim them on every variant.
            do {
                let rewritten: String = try rewriteAndStore(text, base: base, token: token, activePort: activePort, route: rt)
                var lines: [String] = rewritten.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                var insertAt: Int = 1
                for (idx, line) in lines.enumerated() where line.uppercased().hasPrefix("#EXT-X-VERSION") {
                    insertAt = idx + 1
                    break
                }
                lines.insert(contentsOf: mediaLines, at: min(insertAt, lines.count))
                lines = lines.map { line in
                    let up: String = line.uppercased()
                    if up.hasPrefix("#EXT-X-STREAM-INF"), !up.contains("SUBTITLES=") {
                        return line + ",SUBTITLES=\"subs\""
                    }
                    return line
                }
                return reply(c, 200, "application/vnd.apple.mpegurl", Data(lines.joined(separator: "\n").utf8), head: head)
            } catch {
                return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: head)
            }
        }
        // Media playlist (Javrate / GetAV menu route): wrap it as the
        // single variant of a synthetic master. Bandwidth/resolution are
        // the coordinator's stream facts passed in the query; a single
        // variant gives AVPlayer no ABR alternative to switch to.
        let bandwidth: Int = Self.queryValue("bw", in: query).flatMap { Int($0) } ?? 2_500_000
        var streamInf: String = "#EXT-X-STREAM-INF:BANDWIDTH=\(max(100_000, bandwidth))"
        if let res = Self.queryValue("res", in: query),
           res.range(of: #"^\d+x\d+$"#, options: .regularExpression) != nil {
            streamInf += ",RESOLUTION=\(res)"
        }
        streamInf += ",SUBTITLES=\"subs\""
        var master: [String] = ["#EXTM3U", "#EXT-X-VERSION:6"]
        master.append(contentsOf: mediaLines)
        master.append(streamInf)
        master.append(variantURI)
        return reply(c, 200, "application/vnd.apple.mpegurl", Data(master.joined(separator: "\n").utf8), head: head)
    }

    /// `EXT-X-MEDIA` lines for the synthetic renditions. NAME/LANGUAGE
    /// mirror the external track so the coordinator's duplicate matching
    /// (and the menu's （内嵌）/（外挂） pairing) lines up. First track
    /// DEFAULT=YES/AUTOSELECT=YES: with DEFAULT=NO,AUTOSELECT=NO the
    /// legible group stayed empty on device (GetAV plugin evidence).
    private static func syntheticSubtitleMediaLines(token: String, port: UInt16, subs: [HGSubtitle]) -> [String] {
        subs.enumerated().map { (i, sub) in
            let rawName: String = sub.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let name: String = (rawName.isEmpty ? "外挂字幕 \(i + 1)" : rawName)
                .replacingOccurrences(of: "\"", with: "'")
                .replacingOccurrences(of: "\n", with: " ")
            var line: String = "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(name)\",DEFAULT=\(i == 0 ? "YES" : "NO"),AUTOSELECT=YES,FORCED=NO"
            if let lang = normalizedSubtitleLanguage(sub.language, name: name) {
                line += ",LANGUAGE=\"\(lang)\""
            }
            line += ",URI=\"http://\(Self.lanHost()):\(port)/\(token)/sub.m3u8?n=\(i)&rend=1\""
            return line
        }
    }

    private static func normalizedSubtitleLanguage(_ raw: String?, name: String) -> String? {
        let lang: String = (raw ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        switch lang {
        case "zh-cn", "zh-hans", "chi", "zho": return "zh-Hans"
        case "zh-tw", "zh-hk", "zh-hant": return "zh-Hant"
        case "zh": return "zh"
        default:
            if !lang.isEmpty, lang.range(of: #"^[a-z]{2,3}(-[a-z0-9]+)*$"#, options: .regularExpression) != nil {
                return lang
            }
            if name.contains("繁") { return "zh-Hant" }
            if name.contains("简") { return "zh-Hans" }
            if name.contains("中文") || name.contains("中字") { return "zh" }
            return nil
        }
    }

    /// Subtitle rendition playlist (single whole-film WebVTT segment,
    /// the form the plugins already proved on device) and the segment
    /// itself, normalized to WebVTT with `X-TIMESTAMP-MAP` — AVPlayer
    /// requires the map in HLS WebVTT. Cue times are never shifted or
    /// stretched: the segment carries exactly the external file's cues,
    /// the same content the host-drawn route parses.
    private func serveSyntheticSubtitle(_ c: NWConnection, token: String, kind: String, query: String?, head: Bool) async {
        guard let rt = route(token),
              let n = Self.queryValue("n", in: query).flatMap({ Int($0) }),
              rt.pipSubtitles.indices.contains(n) else {
            return reply(c, 404, "text/plain", Data(), head: head)
        }
        let activePort: UInt16 = locked { port != 0 ? port : preferredPort }
        if kind == "sub.m3u8" {
            let playlist: String = [
                "#EXTM3U",
                "#EXT-X-TARGETDURATION:36000",
                "#EXT-X-VERSION:3",
                "#EXT-X-MEDIA-SEQUENCE:0",
                "#EXT-X-PLAYLIST-TYPE:VOD",
                "#EXTINF:36000.0,",
                "http://\(Self.lanHost()):\(activePort)/\(token)/sub.vtt?n=\(n)&rend=1",
                "#EXT-X-ENDLIST",
            ].joined(separator: "\n")
            return reply(c, 200, "application/vnd.apple.mpegurl", Data(playlist.utf8), head: head)
        }
        if let cached = rt.pipSubtitleData[n] {
            if kind == "sub.srt" { return reply(c, 200, "text/srt", Self.vttToSRT(cached), head: head) }
            return reply(c, 200, "text/vtt", cached, head: head)
        }
        let sub: HGSubtitle = rt.pipSubtitles[n]
        guard let url = URL(string: sub.url), url.scheme == "https" || url.scheme == "http" else {
            return reply(c, 404, "text/plain", Data(), head: head)
        }
        do { try await LanPolicy.check(sub.url, lan: rt.lan) }
        catch { return reply(c, 403, "text/plain", Data(error.localizedDescription.utf8), head: head) }
        var req = Self.request(url, rt.headers)
        req.timeoutInterval = 8
        do {
            let got = try await fetchWithRetry(req, session: upstreamControlSession(direct: rt.direct),
                                               limit: 8 << 20, lan: rt.lan, attempts: 2)
            guard (200..<300).contains(got.response.statusCode),
                  let vtt = Self.normalizedWebVTT(got.data, format: sub.format, name: url.lastPathComponent) else {
                return reply(c, 502, "text/plain", Data("subtitle fetch failed".utf8), head: head)
            }
            lock.lock()
            routes[token]?.pipSubtitleData[n] = vtt
            lock.unlock()
            if kind == "sub.srt" { return reply(c, 200, "text/srt", Self.vttToSRT(vtt), head: head) }
            return reply(c, 200, "text/vtt", vtt, head: head)
        } catch {
            return reply(c, Self.status(error), "text/plain", Data(error.localizedDescription.utf8), head: head)
        }
    }

    static func vttToSRT(_ vtt: Data) -> Data {
        var text = String(decoding: vtt, as: UTF8.self)
        text = text.replacingOccurrences(of: "WEBVTT", with: "")
        var out: [String] = []
        var idx = 0
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n").map(String.init)
                .filter { !$0.hasPrefix("X-TIMESTAMP") && !$0.isEmpty }
            guard let ti = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            idx += 1
            out.append("\(idx)")
            out.append(lines[ti].replacingOccurrences(of: ".", with: ","))
            out.append(contentsOf: lines[(ti + 1)...])
            out.append("")
        }
        return Data(out.joined(separator: "\n").utf8)
    }

    /// External subtitle file → HLS-ready WebVTT. VTT passes through
    /// with only the timestamp map inserted when missing; SRT timing
    /// commas become dots; ASS dialogue cues are re-emitted as VTT.
    /// Cue start/end values are copied verbatim in every path.
    static func normalizedWebVTT(_ data: Data, format: String?, name: String) -> Data? {
        let decoded: String
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let s = String(data: data, encoding: .utf16) {
            decoded = s
        } else if let s = String(data: data, encoding: .utf8) {
            decoded = s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s
        } else {
            let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            decoded = String(data: data, encoding: gb) ?? String(decoding: data, as: UTF8.self)
        }
        let text: String = decoded
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let hint: String = ((format ?? "") + " " + name).lowercased()
        let body: String
        if hint.contains("ssa") || hint.contains(".ass") || hint.contains("/ass") || text.contains("[Events]") {
            guard let converted = assToWebVTT(text) else { return nil }
            body = converted
        } else if text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("WEBVTT") {
            body = text
        } else {
            // SRT: same cue blocks, timing commas → dots.
            let lines: [String] = text.split(separator: "\n", omittingEmptySubsequences: false).map { raw in
                let line: String = String(raw)
                guard line.contains("-->") else { return line }
                return line.replacingOccurrences(of: ",", with: ".")
            }
            body = "WEBVTT\n\n" + lines.joined(separator: "\n")
        }
        guard body.contains("-->") else { return nil }
        if body.uppercased().contains("X-TIMESTAMP-MAP") {
            return Data(body.utf8)
        }
        // Insert the map right after the WEBVTT header line (the form
        // GetAV's native route already proved in this app).
        var lines: [String] = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let headerIdx = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("WEBVTT")
        }) else { return nil }
        lines.insert("X-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000", at: headerIdx + 1)
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static func assToWebVTT(_ text: String) -> String? {
        var order: [String] = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        var inEvents: Bool = false
        var cues: [String] = []
        func vttTime(_ raw: Substring) -> String? {
            let parts: [Substring] = raw.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: ",", with: ".").split(separator: ":")
            guard (2...3).contains(parts.count) else { return nil }
            var total: Double = 0
            for p in parts {
                guard let v = Double(p) else { return nil }
                total = total * 60 + v
            }
            let ms: Int = Int((total * 1000).rounded())
            let h: Int = ms / 3_600_000
            let m: Int = (ms / 60_000) % 60
            let s: Int = (ms / 1000) % 60
            let milli: Int = ms % 1000
            return String(format: "%02d:%02d:%02d.%03d", h, m, s, milli)
        }
        for raw in text.split(separator: "\n") {
            let line: String = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inEvents = line.lowercased() == "[events]"; continue }
            guard inEvents else { continue }
            if line.lowercased().hasPrefix("format:") {
                order = line.dropFirst(7).split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            } else if line.lowercased().hasPrefix("dialogue:") {
                let fields: [Substring] = line.dropFirst(9)
                    .split(separator: ",", maxSplits: order.count - 1, omittingEmptySubsequences: false)
                guard let si = order.firstIndex(of: "start"),
                      let ei = order.firstIndex(of: "end"),
                      let ti = order.firstIndex(of: "text"),
                      fields.count > max(si, max(ei, ti)),
                      let start = vttTime(fields[si]),
                      let end = vttTime(fields[ei]) else { continue }
                var body: String = String(fields[ti])
                    .replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n")
                body = body.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    cues.append("\(start) --> \(end)\n\(body)")
                }
            }
        }
        guard !cues.isEmpty else { return nil }
        return "WEBVTT\n\n" + cues.joined(separator: "\n\n") + "\n"
    }

    // MARK: Playlist rewrite

    private static let uriAttrRegex = try? NSRegularExpression(pattern: #"URI\s*=\s*"([^"]+)""#, options: .caseInsensitive)

    private static func queryValue(_ name: String, in query: String?) -> String? {
        guard let query else { return nil }
        let prefix = name + "="
        for pair in query.split(separator: "&") where pair.hasPrefix(prefix) {
            return String(pair.dropFirst(prefix.count))
        }
        return nil
    }

    private func storeInlineSubPlaylists(_ items: [String: InlineSubPlaylist], token: String) {
        guard !items.isEmpty else { return }
        lock.lock()
        if var cur = routes[token] {
            for (k, v) in items where cur.inlineSubPlaylists.count < 64 || cur.inlineSubPlaylists[k] != nil {
                cur.inlineSubPlaylists[k] = v
            }
            routes[token] = cur
        }
        lock.unlock()
    }

    // 1.0.84: cast start position via EXT-X-START instead of trimming
    // (trim reset TV timeline to 0; full playlist made TV download
    // from the beginning too, slowing cast). Timeline stays intact.
    static func playlistWithStart(_ text: String, start: Double) -> String {
        guard start > 1, text.contains("#EXTINF") else { return text }
        var lines = text.split(separator: "\n").map(String.init)
        if let i = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-TARGETDURATION") || $0.hasPrefix("#EXT-X-MEDIA-SEQUENCE") }) {
            lines.insert("#EXT-X-START:TIME-OFFSET=\(Int(start)),PRECISE=YES", at: i + 1)
        } else if lines.first?.hasPrefix("#EXTM3U") == true {
            lines.insert("#EXT-X-START:TIME-OFFSET=\(Int(start)),PRECISE=YES", at: 1)
        }
        return lines.joined(separator: "\n")
    }

    static func trimPlaylist(_ text: String, start: Double) -> String {
        guard start > 0 else { return text }
        var out: [String] = []
        var acc = 0.0
        var pending: [String] = []
        var pendingDur: Double?
        for line in text.split(separator: "\n").map(String.init) {
            if line.hasPrefix("#EXTINF:") {
                pending = [line]
                pendingDur = Double(line.dropFirst(8).split(separator: ",").first ?? "")
            } else if pendingDur != nil, !line.hasPrefix("#") {
                if acc + (pendingDur ?? 0) > start { out.append(contentsOf: pending); out.append(line) }
                acc += pendingDur ?? 0
                pending = []; pendingDur = nil
            } else if pendingDur != nil {
                pending.append(line)
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE") {
                out.append("#EXT-X-MEDIA-SEQUENCE:0")
                out.append("#EXT-X-DISCONTINUITY")
            } else {
                out.append(line)
            }
        }
        if !out.contains("#EXT-X-ENDLIST") { out.append("#EXT-X-ENDLIST") }
        return out.joined(separator: "\n")
    }

    private func rewriteAndStore(
        _ original: String,
        base: URL,
        token: String,
        activePort: UInt16,
        route: Route,
        isSubtitlePlaylist: Bool = false,
        isRenditionPlaylist: Bool = false
    ) throws -> String {
        var subPlaylists: [String: InlineSubPlaylist] = [:]
        let text = try rewrite(
            original,
            base: base,
            token: token,
            activePort: activePort,
            guarded: route.guardedNet != nil,
            hasStaticKey: route.hlsKey != nil,
            isSubtitlePlaylist: isSubtitlePlaylist,
            isRenditionPlaylist: isRenditionPlaylist,
            inlineSubPlaylists: &subPlaylists
        )
        storeInlineSubPlaylists(subPlaylists, token: token)
        return text
    }

    /// Decodes a `data:` URI carrying an embedded HLS playlist so nested playlists longer than FFmpeg's
    /// 4 KB `MAX_URL_SIZE` can be served over loopback HTTP without truncation and participate in proxy routing.
    static func decodeDataPlaylist(_ raw: String) -> String? {
        guard raw.lowercased().hasPrefix("data:"),
              let comma = raw.firstIndex(of: ",") else { return nil }
        let metaStart = raw.index(raw.startIndex, offsetBy: 5)
        let meta = raw[metaStart..<comma].lowercased()
        let payload = String(raw[raw.index(after: comma)...])
        let isBase64 = meta.split(separator: ";").contains { $0.trimmingCharacters(in: .whitespaces) == "base64" }
        let text: String?
        if isBase64 {
            let cleaned = payload.removingPercentEncoding ?? payload
            text = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters).map { String(decoding: $0, as: UTF8.self) }
        } else {
            text = payload.removingPercentEncoding ?? payload
        }
        guard let text, text.utf8.count <= (2 << 20), isValidPlaylist(text) else { return nil }
        return text
    }

    private func rewrite(_ pl: String, base: URL, token: String, activePort: UInt16, guarded: Bool = false, hasStaticKey: Bool = false, isSubtitlePlaylist: Bool = false, isRenditionPlaylist: Bool = false, inlineSubPlaylists: inout [String: InlineSubPlaylist]) throws -> String {
        func local(_ raw: String, _ kind: String, isSubtitle: Bool = false, rendition: Bool = false) -> String {
            if raw.lowercased().hasPrefix("data:") {
                if kind == "p.m3u8", let decoded = Self.decodeDataPlaylist(raw) {
                    let id = PrefetchStore.key((isSubtitle ? "sub:" : "pl:") + raw)
                    inlineSubPlaylists[id] = InlineSubPlaylist(text: decoded, base: base, isSubtitle: isSubtitle, isRendition: rendition || isSubtitle)
                    return "http://\(Self.lanHost()):\(activePort)/\(token)/p.m3u8?d=\(id)"
                }
                return raw
            }
            guard let u = URL(string: raw, relativeTo: base)?.absoluteURL else { return raw }
            return "http://\(Self.lanHost()):\(activePort)/\(token)/\(kind)?u=\(Self.b64(u.absoluteString))" + (rendition ? "&rend=1" : "")
        }
        func replaceURI(in line: String, transform: (String) -> String) -> String {
            guard let regex = Self.uriAttrRegex,
                  let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let range = Range(match.range(at: 1), in: line) else { return line }
            return line.replacingCharacters(in: range, with: transform(String(line[range])))
        }
        var expectPlaylist = false
        return try pl.split(separator: "\n", omittingEmptySubsequences: false).map { raw -> String in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let up = line.uppercased()
            if guarded && (up.hasPrefix("#EXT-X-CONTENT-STEERING") || up.hasPrefix("#EXT-X-BYTERANGE") || up.contains("BYTERANGE=")) {throw LegadoError.rule("安全播放暂不支持此 HLS steering/byterange 扩展")}
            if guarded && line.hasPrefix("#") && line.range(of:"URI\\s*=",options:[.regularExpression,.caseInsensitive]) != nil {
                let supported=["#EXT-X-KEY:","#EXT-X-MAP:","#EXT-X-MEDIA:","#EXT-X-I-FRAME-STREAM-INF:","#EXT-X-SESSION-KEY:","#EXT-X-PRELOAD-HINT:","#EXT-X-RENDITION-REPORT:"]
                guard supported.contains(where:up.hasPrefix),let regex=Self.uriAttrRegex,let match=regex.firstMatch(in:line,range:NSRange(line.startIndex...,in:line)),let range=Range(match.range(at:1),in:line) else{throw LegadoError.rule("安全播放不支持此含外部资源的 HLS 标签")}
                let isMediaSub = up.hasPrefix("#EXT-X-MEDIA:") && up.contains("TYPE=SUBTITLES")
                let kind=(up.hasPrefix("#EXT-X-MEDIA:") || up.hasPrefix("#EXT-X-I-FRAME") || up.hasPrefix("#EXT-X-RENDITION-REPORT:")) ? "p.m3u8" : "r"
                return line.replacingCharacters(in:range,with:local(String(line[range]),kind,isSubtitle:isMediaSub,rendition:up.hasPrefix("#EXT-X-MEDIA:") || up.hasPrefix("#EXT-X-I-FRAME")))
            }
            if up.hasPrefix("#EXT-X-STREAM-INF") { expectPlaylist = true; return line }
            if up.hasPrefix("#EXT-X-KEY") || up.hasPrefix("#EXT-X-MAP") || up.hasPrefix("#EXT-X-MEDIA") || up.hasPrefix("#EXT-X-I-FRAME-STREAM-INF") {
                if up.hasPrefix("#EXT-X-KEY"), hasStaticKey {
                    return replaceURI(in: line) { _ in "http://\(Self.lanHost()):\(activePort)/\(token)/k.key" }
                }
                let isMediaSub = up.hasPrefix("#EXT-X-MEDIA") && up.contains("TYPE=SUBTITLES")
                let kind = up.hasPrefix("#EXT-X-MEDIA") || up.hasPrefix("#EXT-X-I-FRAME") ? "p.m3u8" : "r"
                return replaceURI(in: line) { local($0, kind, isSubtitle: isMediaSub, rendition: up.hasPrefix("#EXT-X-MEDIA") || up.hasPrefix("#EXT-X-I-FRAME")) }
            }
            if line.isEmpty || line.hasPrefix("#") { return line }
            defer { expectPlaylist = false }
            let resolvedPath = (URL(string: line, relativeTo: base)?.path ?? line).lowercased()
            let isPlaylist = expectPlaylist || resolvedPath.hasSuffix(".m3u8") || resolvedPath.hasSuffix(".m3u")
            let isSubSeg = !isPlaylist && (isSubtitlePlaylist || [".vtt", ".webvtt", ".srt", ".ass", ".ssa", ".ttml"].contains { resolvedPath.hasSuffix($0) })
            return local(line, isPlaylist ? "p.m3u8" : (isSubSeg ? "r" : "s.ts"), rendition: isRenditionPlaylist && !isPlaylist)
        }.joined(separator: "\n")
    }

    // MARK: Helpers

    static let imageSegmentExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "webp", "ico"]

    /// Validates that a playlist response actually begins with `#EXTM3U` (ignoring UTF-8 BOM & leading whitespace).
    static func isValidPlaylist(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \r\n\t"))
        return trimmed.prefix(7).uppercased() == "#EXTM3U"
    }

    static func isNonMediaContentType(_ raw: String?) -> Bool {
        guard let mime = raw?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces), !mime.isEmpty else { return false }
        return mime == "text/html" || mime == "text/plain" || mime == "application/json" || mime == "application/xml" || mime == "text/xml"
    }

    static func looksLikeDisguisedImage(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(12))
        guard b.count >= 4 else { return false }
        if isPNG(data) { return true }
        if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return true }                       // JPEG
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38 { return true }       // GIF8
        if b[0] == 0x42 && b[1] == 0x4D { return true }                                       // BMP
        if b.count >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
           b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return true }     // WEBP
        return false
    }

    static func normalizeSegment(_ data: Data, strip: Bool) -> Data {
        let unwrapped = isPNG(data) ? unwrapRoUdPNG(data) : data
        if strip || looksLikeDisguisedImage(unwrapped) {
            return stripFakeHeader(unwrapped)
        }
        return unwrapped
    }

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    static func isPNG(_ data: Data) -> Bool {
        data.count >= 8 && data.prefix(8).elementsEqual(pngSignature)
    }

    /// Unwrap PNG `roUd` chunk encapsulation (used for disguised HLS playlists and MPEG-TS segments):
    /// flag 0x00 = raw payload, flag 0x01 = zlib-compressed payload. Returns `data` untouched when not PNG `roUd`.
    static func unwrapRoUdPNG(_ data: Data, maxBytes: Int = 32 << 20) -> Data {
        guard isPNG(data) else { return data }
        var off = 8
        let total = data.count
        while off + 12 <= total {
            let b0 = Int(data[data.index(data.startIndex, offsetBy: off)])
            let b1 = Int(data[data.index(data.startIndex, offsetBy: off + 1)])
            let b2 = Int(data[data.index(data.startIndex, offsetBy: off + 2)])
            let b3 = Int(data[data.index(data.startIndex, offsetBy: off + 3)])
            let chunkLen = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            guard chunkLen >= 0, off + 12 + chunkLen <= total else { break }
            let t0 = data[data.index(data.startIndex, offsetBy: off + 4)]
            let t1 = data[data.index(data.startIndex, offsetBy: off + 5)]
            let t2 = data[data.index(data.startIndex, offsetBy: off + 6)]
            let t3 = data[data.index(data.startIndex, offsetBy: off + 7)]
            if t0 == 0x72 && t1 == 0x6F && t2 == 0x55 && t3 == 0x64 { // "roUd"
                guard chunkLen >= 1 else { break }
                let payloadStart = data.index(data.startIndex, offsetBy: off + 8)
                let flag = data[payloadStart]
                let body = data[data.index(after: payloadStart)..<data.index(payloadStart, offsetBy: chunkLen)]
                if flag == 0x00 {
                    return body.count <= maxBytes ? Data(body) : data
                }
                if flag == 0x01, let inflated = inflateZlib(Data(body), maxBytes: maxBytes) {
                    return inflated
                }
                if let inflated = inflateZlib(Data(data[payloadStart..<data.index(payloadStart, offsetBy: chunkLen)]), maxBytes: maxBytes) {
                    return inflated
                }
                return Data(body)
            }
            off += 12 + chunkLen
        }
        return data
    }

    private static func inflateZlib(_ src: Data, maxBytes: Int) -> Data? {
        func run(windowBits: Int32) -> Data? {
            var stream = z_stream()
            guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
            defer { inflateEnd(&stream) }
            var out = Data()
            let chunkSize = 65_536
            var buf = [UInt8](repeating: 0, count: chunkSize)
            var status: Int32 = Z_OK
            src.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: Bytef.self) else { status = Z_DATA_ERROR; return }
                stream.next_in = UnsafeMutablePointer(mutating: base)
                stream.avail_in = uInt(src.count)
                while status == Z_OK {
                    let produced: Int = buf.withUnsafeMutableBytes { outRaw in
                        stream.next_out = outRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                        stream.avail_out = uInt(chunkSize)
                        status = inflate(&stream, Z_NO_FLUSH)
                        return chunkSize - Int(stream.avail_out)
                    }
                    if produced > 0 {
                        if out.count + produced > maxBytes { status = Z_BUF_ERROR; return }
                        out.append(buf, count: produced)
                    }
                    if status == Z_STREAM_END { break }
                }
            }
            return status == Z_STREAM_END ? out : nil
        }
        return run(windowBits: MAX_WBITS) ?? run(windowBits: -MAX_WBITS)
    }

    /// Drop junk in front of the first MPEG-TS sync byte that repeats on a 188-byte stride 5×.
    /// Plain TS (already starting with 0x47) is returned unchanged.
    static func stripFakeHeader(_ data: Data) -> Data {
        let d = [UInt8](data)
        guard d.count > 188 * 5, d[0] != 0x47 else { return data }
        let limit = min(d.count - 188 * 4 - 1, 8000)
        guard limit > 0 else { return data }
        for i in 0..<limit where d[i] == 0x47 {
            if (1..<5).allSatisfy({ d[i + 188 * $0] == 0x47 }) { return Data(d[i...]) }
        }
        return data
    }

    static func b64(_ s: String) -> String {
        Data(s.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func unb64(_ s: String) -> String? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t).map { String(decoding: $0, as: UTF8.self) }
    }
}
