import Foundation
import UIKit
import Darwin
import CFNetwork

/// Per-plugin cookie jar. Never shared with `HTTPCookieStorage.shared`, other plugins, WebKit's default store,
/// TDLib or any built-in source. Persisted under the plugin's own directory.
final class PluginCookieJar: @unchecked Sendable {
    private let lock = NSLock()
    private var cookies: [HTTPCookie] = []
    private let file: URL?
    let persistSessionCookies: Bool

    init(file: URL?, persistSessionCookies: Bool = false) {
        self.file = file
        self.persistSessionCookies = persistSessionCookies
        if let file, let d = try? Data(contentsOf: file),
           let arr = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [[String: Any]] {
            cookies = arr.compactMap { HTTPCookie(properties: Dictionary(uniqueKeysWithValues: $0.map { (HTTPCookiePropertyKey($0.key), $0.value) })) }
        }
    }

    func cookies(for url: URL, shareRules: [PluginManifest.Permissions.CookieShareRule] = []) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        var matched = cookies.filter { c in
            if let e = c.expiresDate, e < now { return false }
            if c.isSecure && url.scheme != "https" { return false }
            let d = c.domain.lowercased()
            let domainOK = d.hasPrefix(".") ? (host == String(d.dropFirst()) || host.hasSuffix(d)) : host == d
            return domainOK && path.hasPrefix(c.path.isEmpty ? "/" : c.path)
        }
        guard !shareRules.isEmpty, url.scheme?.lowercased() == "https" else { return matched }
        var seen = Set(matched.map(\.name))
        for rule in shareRules {
            let targetMatch = rule.to.contains { DomainRule($0)?.matches(host) == true }
            guard targetMatch, let fromRule = DomainRule(rule.from) else { continue }
            let allowedNames = Set(rule.names)
            let fromHost = rule.from.lowercased().replacingOccurrences(of: "*.", with: "")
            for c in cookies {
                if let e = c.expiresDate, e < now { continue }
                guard allowedNames.contains(c.name), !seen.contains(c.name) else { continue }
                let rawDomain = c.domain.lowercased()
                let cookieHost = rawDomain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let parentMatch = rawDomain.hasPrefix(".") && !cookieHost.isEmpty && (fromHost == cookieHost || fromHost.hasSuffix(".\(cookieHost)"))
                if fromRule.matches(cookieHost) || parentMatch {
                    matched.append(c)
                    seen.insert(c.name)
                }
            }
        }
        return matched
    }

    func store(_ headers: [AnyHashable: Any], for url: URL) {
        var fields: [String: String] = [:]
        for (k, v) in headers { if let k = k as? String { fields[k] = "\(v)" } }
        let new = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !new.isEmpty else { return }
        add(new)
    }

    func add(_ new: [HTTPCookie]) {
        lock.lock()
        for c in new {
            cookies.removeAll { $0.name == c.name && $0.domain.lowercased() == c.domain.lowercased() && $0.path == c.path }
            if c.expiresDate.map({ $0 > Date() }) ?? true { cookies.append(c) }
        }
        if cookies.count > 300 { cookies.removeFirst(cookies.count - 300) }
        lock.unlock()
        persist()
    }

    var all: [HTTPCookie] { lock.lock(); defer { lock.unlock() }; return cookies }
    func clear() { lock.lock(); cookies = []; lock.unlock(); persist() }

    /// Portable JSON snapshot for cross-device backup/restore.
    func exportJSONData() -> Data? {
        let now = Date()
        lock.lock()
        let arr: [[String: Any]] = cookies.compactMap { c in
            if let e = c.expiresDate, e <= now { return nil }
            var item: [String: Any] = [
                "name": c.name,
                "value": c.value,
                "domain": c.domain,
                "path": c.path.isEmpty ? "/" : c.path,
                "secure": c.isSecure,
            ]
            if let e = c.expiresDate { item["expiresMs"] = Int64((e.timeIntervalSince1970 * 1000.0).rounded()) }
            return item
        }
        lock.unlock()
        guard !arr.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: arr)
    }

    func importJSONData(_ data: Data) {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        let now = Date()
        lock.lock()
        let existing = cookies
        lock.unlock()
        var changed = false
        var imported: [HTTPCookie] = []
        for item in arr {
            guard let name = item["name"] as? String, !name.isEmpty,
                  let value = item["value"] as? String,
                  let domain = item["domain"] as? String, !domain.isEmpty else { continue }
            let exp: Date? = (item["expiresMs"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000.0) }
            if let exp, exp <= now { continue }
            let path = (item["path"] as? String)?.isEmpty == false ? (item["path"] as! String) : "/"
            let secure = (item["secure"] as? Bool) == true
            let normDomain = domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let alreadyPresent = existing.contains { c in
                c.name == name
                    && c.value == value
                    && c.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == normDomain
                    && (c.path.isEmpty ? "/" : c.path) == path
                    && c.isSecure == secure
                    && (c.expiresDate == nil || c.expiresDate! > now)
            }
            if !alreadyPresent { changed = true }
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: path,
                .expires: exp ?? Date(timeIntervalSinceNow: 30 * 24 * 3600),
            ]
            if secure { props[.secure] = "TRUE" }
            if let hc = HTTPCookie(properties: props) { imported.append(hc) }
        }
        if changed && !imported.isEmpty { add(imported) }
    }

    private func persist() {
        guard let file else { return }
        lock.lock()
        let arr = cookies.filter { persistSessionCookies || !$0.isSessionOnly }.compactMap { c -> [String: Any]? in
            guard let p = c.properties else { return nil }
            return Dictionary(uniqueKeysWithValues: p.map { ($0.key.rawValue, $0.value) })
        }
        lock.unlock()
        if let d = try? PropertyListSerialization.data(fromPropertyList: arr, format: .binary, options: 0) {
            try? d.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }
}

/// Blocks loopback / private / link-local / multicast targets (protects the app's own 127.0.0.1 proxy,
/// the LAN, and DNS-rebinding of an allow-listed domain onto those ranges).
enum NetGuard {
    static func isBlockedIP(_ s: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, s, &v4) == 1 {
            let b = withUnsafeBytes(of: v4.s_addr) { Array($0) }   // network order
            switch (b[0], b[1]) {
            case (0, _), (10, _), (127, _): return true
            case (169, 254), (192, 168): return true
            case (172, 16...31): return true
            case (100, 64...127): return true                      // CGNAT
            case (224...255, _): return true                       // multicast / reserved / broadcast
            default: return false
            }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, s, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            if b.allSatisfy({ $0 == 0 }) { return true }                                  // ::
            if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }           // ::1
            if b[0] & 0xfe == 0xfc { return true }                                        // fc00::/7
            if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return true }                        // fe80::/10
            if b[0] == 0xff { return true }                                               // multicast
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {     // v4-mapped
                return isBlockedIP("\(b[12]).\(b[13]).\(b[14]).\(b[15])")
            }
            return false
        }
        return false
    }

    static func isIPLiteral(_ host: String) -> Bool {
        var a = in_addr(), b = in6_addr()
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return inet_pton(AF_INET, h, &a) == 1 || inet_pton(AF_INET6, h, &b) == 1
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (Date, Bool)] = [:]
    /// Test hook: host → addresses.
    nonisolated(unsafe) static var resolverOverride: ((String) -> [String])?

    private static func isIPv6ULA(_ s: String) -> Bool {
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, s, &v6) == 1 else { return false }
        let b0 = withUnsafeBytes(of: v6) { $0[0] }
        return (b0 & 0xfe) == 0xfc
    }

    /// True when the OS has an HTTP/HTTPS/SOCKS/PAC proxy enabled.
    /// Under system proxies (e.g. Clash/Shadowrocket/Surge), local `getaddrinfo` bypasses the proxy and can stall
    /// on polluted or unreachable DNS even though `URLSession` connects immediately through the proxy.
    private static func hasSystemProxy() -> Bool {
        guard let raw = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return false }
        if (raw[kCFNetworkProxiesHTTPEnable as String] as? NSNumber)?.boolValue == true { return true }
        if (raw["HTTPSEnable"] as? NSNumber)?.boolValue == true { return true }
        if (raw["SOCKSEnable"] as? NSNumber)?.boolValue == true { return true }
        if (raw["ProxyAutoConfigEnable"] as? NSNumber)?.boolValue == true { return true }
        return false
    }

    /// True when any address the host resolves to is in a blocked range. Blocking call (plugin thread).
    static func resolvesToBlocked(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local") { return true }
        if isIPLiteral(h) { return isBlockedIP(h) }
        if resolverOverride == nil && hasSystemProxy() { return false }
        cacheLock.lock()
        if let (t, v) = cache[h], !v, Date().timeIntervalSince(t) < 300 { cacheLock.unlock(); return false }
        cacheLock.unlock()
        let addrs = resolverOverride?(h) ?? resolve(h)
        if addrs.isEmpty {
            // Cache failed/timed-out lookups briefly so batch operations don't stall repeatedly on the same host.
            cacheLock.lock(); cache[h] = (Date(), false); cacheLock.unlock()
            return false
        }
        let hasAllowed = addrs.contains { !isBlockedIP($0) }
        // Proxy Fake-IP (Clash / sing-box) often returns a 198.18.x.x IPv4 paired with an fc00::/18 IPv6;
        // do not block the whole host for the companion Fake-IPv6 when an allowed address is present.
        let blocked = addrs.contains { isBlockedIP($0) && !(hasAllowed && isIPv6ULA($0)) }
        if !blocked {
            cacheLock.lock(); cache[h] = (Date(), false); cacheLock.unlock()
        }
        return blocked
    }

    static func resolve(_ host: String) -> [String] {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }
        var out: [String] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let a = p {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a.pointee.ai_addr, a.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: buf))
            }
            p = a.pointee.ai_next
        }
        return out
    }
}

/// Test / UI-test hook that answers plugin requests offline.
enum PluginFixtures {
    struct Reply { var status = 200; var headers: [String: String] = [:]; var body: Data }
    nonisolated(unsafe) static var responder: ((URLRequest) -> Reply?)?
}

/// The only network path a plugin has. Every request (and every redirect hop) must hit an allow-listed
/// domain that does not resolve to loopback/private ranges. Cookies come from the plugin's own jar only.
final class PluginNet: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    struct Response { var status: Int; var url: URL; var headers: [String: String]; var body: Data }

    let pluginID: String
    let jar: PluginCookieJar
    private let policy: () -> DomainPolicy
    private let shareRules: () -> [PluginManifest.Permissions.CookieShareRule]
    private let onUnauthorizedDomain: ((String) -> Bool)?
    private let log: (String) -> Void
    private var session: URLSession!
    private var directSession: URLSession!
    private let lock = NSLock()
    private var cancelled = false
    private var redirectInfo: [Int: (follow: Bool, blocked: String?, hops: Int, extraCookies: [String: String])] = [:]
    private var window: [Date] = []
    static let maxBody = 20 * 1024 * 1024
    /// Unit tests: URLProtocol stubs (exercise the real redirect / cookie path).
    nonisolated(unsafe) static var testProtocolClasses: [AnyClass]?
    static let perMinute = 360

    init(
        pluginID: String,
        jar: PluginCookieJar,
        policy: @escaping () -> DomainPolicy,
        shareRules: @escaping () -> [PluginManifest.Permissions.CookieShareRule] = { [] },
        onUnauthorizedDomain: ((String) -> Bool)? = nil,
        log: @escaping (String) -> Void
    ) {
        self.pluginID = pluginID
        self.jar = jar
        self.policy = policy
        self.shareRules = shareRules
        self.onUnauthorizedDomain = onUnauthorizedDomain
        self.log = log
        super.init()
        func makeConfig(direct: Bool) -> URLSessionConfiguration {
            let c = URLSessionConfiguration.ephemeral
            c.httpCookieStorage = nil
            c.httpShouldSetCookies = false
            c.httpCookieAcceptPolicy = .never
            c.urlCache = nil
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            c.timeoutIntervalForRequest = 20
            c.timeoutIntervalForResource = 60
            c.httpMaximumConnectionsPerHost = 4
            if direct {
                c.connectionProxyDictionary = [
                    "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                    "HTTPProxy": "", "HTTPSProxy": "", "SOCKSProxy": "",
                ]
            }
            if let extra = Self.testProtocolClasses { c.protocolClasses = extra + (c.protocolClasses ?? []) }
            return c
        }
        session = URLSession(configuration: makeConfig(direct: false), delegate: self, delegateQueue: nil)
        directSession = URLSession(configuration: makeConfig(direct: true), delegate: self, delegateQueue: nil)
    }

    deinit {
        cancel()
    }
    /// Owning transient media route ended: stop in-flight network and release URLSession's delegate retain.
    func cancel() {
        lock.lock()
        let already = cancelled
        cancelled = true
        if !already {
            session?.invalidateAndCancel()
            directSession?.invalidateAndCancel()
        }
        lock.unlock()
    }

    /// Throws E_PERMISSION when the URL is not reachable for this plugin.
    func check(_ url: URL, allowPrompt: Bool = true) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw PluginError.runtime(code: "E_PERMISSION", message: "只允许 http/https：\(url.absoluteString.prefix(80))")
        }
        guard url.user == nil, url.password == nil else { throw PluginError.runtime(code:"E_PERMISSION",message:"网址不可携带凭证") }
        guard let host = url.host?.lowercased(), !host.isEmpty else { throw PluginError.runtime(code: "E_PERMISSION", message: "地址没有域名") }
        if NetGuard.isIPLiteral(host) { throw PluginError.runtime(code: "E_PERMISSION", message: "不允许直接访问 IP：\(host)") }
        if url.port != nil && url.port != 443 && url.port != 80 { throw PluginError.runtime(code: "E_PERMISSION", message: "不允许非标准端口：\(host):\(url.port!)") }
        if !policy().allows(host) {
            if allowPrompt, DomainRule(host) != nil, onUnauthorizedDomain?(host) == true, policy().allows(host) {
                // Newly authorized by user; continue to DNS SSRF validation below.
            } else {
                throw PluginError.runtime(code: "E_PERMISSION", message: "域名未授权：\(host)")
            }
        }
        if PluginFixtures.responder == nil, NetGuard.resolvesToBlocked(host) {
            throw PluginError.runtime(code: "E_PERMISSION", message: "\(host) 解析到本机/内网地址，已拦截")
        }
    }

    func allowed(_ url: URL) -> Bool { (try? check(url, allowPrompt: false)) != nil }

    static let forbiddenHeaders: Set<String> = ["cookie", "cookie2", "host", "proxy-authorization", "connection",
                                                "content-length", "transfer-encoding", "te", "upgrade", "proxy-connection", "keep-alive"]

    /// Synchronous on purpose: runs on the plugin's own thread while the script waits.
    func perform(_ req0: URLRequest, follow: Bool = true, timeout: TimeInterval = 20, direct: Bool = false, extraCookies: [String: String] = [:]) throws -> Response {
        guard let url = req0.url else { throw PluginError.runtime(code: "E_PERMISSION", message: "地址无效") }
        do { try check(url) } catch { log("✕ 拦截 \(url.host ?? "?") · \(error.localizedDescription)"); throw error }
        try rateLimit()
        var req = req0
        req.timeoutInterval = min(max(timeout, 1), 60)
        for (k, _) in req.allHTTPHeaderFields ?? [:] where Self.forbiddenHeaders.contains(k.lowercased()) { req.setValue(nil, forHTTPHeaderField: k) }
        applyCookies(&req, extraCookies: extraCookies)
        let start = Date()
        if let fx = PluginFixtures.responder {
            guard let r = fx(req) else { throw PluginError.runtime(code: "E_NETWORK", message: "fixture missing \(url.absoluteString)") }
            jar.store(r.headers, for: url)
            log("\(r.status) \(req.httpMethod ?? "GET") \(url.host ?? "")\(url.path) · fixture")
            return Response(status: r.status, url: url, headers: r.headers, body: r.body)
        }
        let sem = DispatchSemaphore(value: 0)
        var result: Result<(Data, HTTPURLResponse), Error> = .failure(PluginError.runtime(code: "E_NETWORK", message: "no response"))
        let task: URLSessionDataTask = try {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { throw PluginError.runtime(code: "E_NETWORK", message: "请求已取消") }
            let activeSession = direct ? directSession! : session!
            let t = activeSession.dataTask(with: req) { d, r, e in
                if let e { result = .failure(e) }
                else if let h = r as? HTTPURLResponse { result = .success((d ?? Data(), h)) }
                sem.signal()
            }
            redirectInfo[t.taskIdentifier] = (follow, nil, 0, extraCookies)
            return t
        }()
        task.resume()
        sem.wait()
        lock.lock(); let info = redirectInfo.removeValue(forKey: task.taskIdentifier); lock.unlock()
        if let blocked = info?.blocked {
            log("✕ 跳转被拦截 \(url.host ?? "") → \(blocked)")
            throw PluginError.runtime(code: "E_PERMISSION", message: "跳转到未授权地址：\(blocked)")
        }
        switch result {
        case .failure(let e):
            let ns = e as NSError
            // A site request timing out is a network failure, not a plugin script
            // timeout: E_TIMEOUT feeds the auto-disable watchdog, so a slow site
            // must not get the plugin disabled after three playback retries.
            let code = "E_NETWORK"
            log("✕ \(req.httpMethod ?? "GET") \(url.host ?? "")\(url.path) · \(ns.localizedDescription)")
            throw PluginError.runtime(code: code, message: "\(url.host ?? "")：\(ns.localizedDescription)")
        case .success(let (data, http)):
            let final = http.url ?? url
            jar.store(http.allHeaderFields, for: final)
            if data.count > Self.maxBody { throw PluginError.runtime(code: "E_NETWORK", message: "响应超过 20MB") }
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields { if let k = k as? String { headers[k.lowercased()] = "\(v)" } }
            log("\(http.statusCode) \(req.httpMethod ?? "GET") \(final.host ?? "")\(final.path) · \(data.count)B · \(Int(Date().timeIntervalSince(start) * 1000))ms")
            return Response(status: http.statusCode, url: final, headers: headers, body: data)
        }
    }

    private func applyCookies(_ req: inout URLRequest, extraCookies: [String: String] = [:]) {
        guard let u = req.url else { return }
        let cs = jar.cookies(for: u, shareRules: shareRules())
        req.setValue(nil, forHTTPHeaderField: "Cookie")
        var parts: [String] = []
        var seen = Set<String>()
        for c in cs where !c.name.isEmpty {
            parts.append("\(c.name)=\(c.value)")
            seen.insert(c.name)
        }
        if !extraCookies.isEmpty {
            for k in extraCookies.keys.sorted() where !seen.contains(k) {
                if let v = extraCookies[k] {
                    parts.append("\(k)=\(v)")
                    seen.insert(k)
                }
            }
        }
        if !parts.isEmpty {
            req.setValue(parts.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
    }

    private func rateLimit() throws {
        let deadline = Date().addingTimeInterval(PluginFixtures.responder == nil ? 15.0 : 0.0)
        while true {
            var waitSec: TimeInterval = 0
            lock.lock()
            if cancelled {
                lock.unlock()
                throw PluginError.runtime(code: "E_NETWORK", message: "请求已取消")
            }
            let now = Date()
            window.removeAll { now.timeIntervalSince($0) > 60 }
            if window.count < Self.perMinute {
                window.append(now)
                lock.unlock()
                return
            }
            let oldest = window[0]
            waitSec = max(0.05, 60.0 - now.timeIntervalSince(oldest))
            lock.unlock()

            if Date().addingTimeInterval(min(waitSec, 0.25)) > deadline {
                throw PluginError.runtime(code: "E_RATE_LIMIT", message: "每分钟最多 \(Self.perMinute) 次请求")
            }
            Thread.sleep(forTimeInterval: min(waitSec, 0.25))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let from = response.url { jar.store(response.allHeaderFields, for: from) }
        lock.lock()
        var info = redirectInfo[task.taskIdentifier] ?? (true, nil, 0, [:])
        info.hops += 1
        lock.unlock()
        guard info.follow, info.hops <= 10 else { completionHandler(nil); return }
        guard let next = request.url else { completionHandler(nil); return }
        if let _ = try? check(next) {
            var r = request
            applyCookies(&r, extraCookies: info.extraCookies)
            lock.lock(); redirectInfo[task.taskIdentifier] = info; lock.unlock()
            completionHandler(r)
        } else {
            info.blocked = next.host ?? next.absoluteString
            lock.lock(); redirectInfo[task.taskIdentifier] = info; lock.unlock()
            task.cancel()
            completionHandler(nil)
        }
    }
}

/// Interactive user consent gate when a plugin attempts to access a public domain not yet in its manifest or `extraDomains`.
/// Coalesces concurrent requests for the same `(pluginID, host)`, serializes prompt dialogs so wildcard approval unlocks
/// queued sibling subdomains immediately, caches user denials briefly to avoid popup storms, and never prompts on IP/LAN hosts.
@MainActor
final class PluginDomainAuthorizer {
    enum Decision: Equatable, Sendable {
        case allowHost
        case allowWildcard
        case deny
    }

    static let shared = PluginDomainAuthorizer()
    nonisolated static let denyCooldown: TimeInterval = 60
    /// Test hook overriding interactive UI presentation in unit tests.
    nonisolated(unsafe) static var testHandler: ((_ pluginID: String, _ host: String, _ suggestedWildcard: String?) -> Decision)?

    private var inflight: [String: Task<Bool, Never>] = [:]
    private var deniedUntil: [String: Date] = [:]
    private var isPresentingDialog = false
    private var dialogWaiters: [CheckedContinuation<Void, Never>] = []

    func clearDenials(for pluginID: String? = nil) {
        if let pluginID {
            let prefix = pluginID + "#"
            deniedUntil = deniedUntil.filter { !$0.key.hasPrefix(prefix) }
        } else {
            deniedUntil.removeAll()
        }
    }

    nonisolated static func resetForTesting() {
        testHandler = nil
        if Thread.isMainThread {
            MainActor.assumeIsolated { shared.clearDenials() }
        } else {
            let sem = DispatchSemaphore(value: 0)
            Task { @MainActor in shared.clearDenials(); sem.signal() }
            sem.wait()
        }
    }

    nonisolated static func requestApprovalBlocking(
        pluginID: String,
        pluginName: String,
        host: String,
        isAlreadyAllowed: @escaping @Sendable () -> Bool = { false },
        onGrant: @escaping @Sendable (String) -> Void = { _ in }
    ) -> Bool {
        guard !Thread.isMainThread else { return false }
        guard let exact = DomainRule(host), !exact.wildcard, !NetGuard.isIPLiteral(exact.suffix) else { return false }
        if testHandler == nil && NSClassFromString("XCTestCase") != nil {
            return false
        }
        if PluginFixtures.responder == nil && NetGuard.resolvesToBlocked(exact.suffix) {
            return false
        }
        final class Box: @unchecked Sendable { var ok = false }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let normalizedHost = exact.suffix
        Task { @MainActor in
            box.ok = await shared.requestApproval(
                pluginID: pluginID,
                pluginName: pluginName,
                exactHost: normalizedHost,
                isAlreadyAllowed: isAlreadyAllowed,
                onGrant: onGrant
            )
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 60) == .success else { return false }
        return box.ok
    }

    nonisolated static func requestApprovalAsync(
        pluginID: String,
        pluginName: String,
        host: String,
        isAlreadyAllowed: @escaping @Sendable () -> Bool = { false },
        onGrant: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> Bool {
        guard let exact = DomainRule(host), !exact.wildcard, !NetGuard.isIPLiteral(exact.suffix) else { return false }
        if testHandler == nil && NSClassFromString("XCTestCase") != nil {
            return false
        }
        let normalizedHost = exact.suffix
        if PluginFixtures.responder == nil {
            let blocked = await Task.detached { NetGuard.resolvesToBlocked(normalizedHost) }.value
            if blocked { return false }
        }
        return await shared.requestApproval(
            pluginID: pluginID,
            pluginName: pluginName,
            exactHost: normalizedHost,
            isAlreadyAllowed: isAlreadyAllowed,
            onGrant: onGrant
        )
    }

    private static func storeMatchingRule(pluginID: String, host: String) -> String? {
        guard let rec = PluginStore.snapshot(pluginID) else { return nil }
        for raw in (rec.manifest.httpDomains + rec.manifest.mediaDomains + rec.extraDomains) {
            if let r = DomainRule(raw), r.matches(host) { return r.text }
        }
        return nil
    }

    private func requestApproval(
        pluginID: String,
        pluginName: String,
        exactHost: String,
        isAlreadyAllowed: @escaping @Sendable () -> Bool,
        onGrant: @escaping @Sendable (String) -> Void
    ) async -> Bool {
        if isAlreadyAllowed() { return true }
        if let matched = Self.storeMatchingRule(pluginID: pluginID, host: exactHost) {
            onGrant(matched)
            return true
        }
        let key = "\(pluginID)#\(exactHost)"
        if let until = deniedUntil[key], until > Date() {
            return false
        }
        if let existing = inflight[key] {
            return await existing.value
        }
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            while self.isPresentingDialog {
                await withCheckedContinuation { self.dialogWaiters.append($0) }
            }
            self.isPresentingDialog = true
            defer {
                self.isPresentingDialog = false
                if !self.dialogWaiters.isEmpty {
                    self.dialogWaiters.removeFirst().resume()
                }
            }
            if isAlreadyAllowed() { return true }
            if let matched = Self.storeMatchingRule(pluginID: pluginID, host: exactHost) {
                onGrant(matched)
                return true
            }
            if let until = self.deniedUntil[key], until > Date() {
                return false
            }
            let wild = DomainRule.suggestedWildcard(for: exactHost)
            let decision: Decision
            if let handler = Self.testHandler {
                decision = handler(pluginID, exactHost, wild)
            } else {
                guard NSClassFromString("XCTestCase") == nil else { return false }
                guard let shown = await self.presentAlert(pluginName: pluginName, host: exactHost, wildcard: wild) else {
                    return false
                }
                decision = shown
            }
            switch decision {
            case .allowWildcard:
                let chosen = wild ?? exactHost
                _ = PluginStore.shared.addDomain(pluginID, chosen)
                onGrant(chosen)
                return true
            case .allowHost:
                _ = PluginStore.shared.addDomain(pluginID, exactHost)
                onGrant(exactHost)
                return true
            case .deny:
                self.deniedUntil[key] = Date().addingTimeInterval(Self.denyCooldown)
                PluginLog.add(pluginID, "✕ 用户拒绝授权新域名 \(exactHost)")
                return false
            }
        }
        inflight[key] = task
        let ok = await task.value
        inflight.removeValue(forKey: key)
        return ok
    }

    private func topPresenter() async -> UIViewController? {
        for attempt in 0..<4 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard UIApplication.shared.applicationState == .active else { continue }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let activeScenes = scenes.filter { $0.activationState == .foregroundActive }
            let window = (activeScenes.isEmpty ? scenes : activeScenes)
                .flatMap(\.windows)
                .first(where: { $0.isKeyWindow })
                ?? activeScenes.first?.windows.first
            guard var top = window?.rootViewController else { continue }
            while let presented = top.presentedViewController, !presented.isBeingDismissed {
                top = presented
            }
            if top.isBeingPresented || top.isBeingDismissed || top is UIAlertController {
                continue
            }
            return top
        }
        return nil
    }

    private func presentAlert(pluginName: String, host: String, wildcard: String?) async -> Decision? {
        guard let presenter = await topPresenter() else { return nil }
        return await withCheckedContinuation { cont in
            let alert = UIAlertController(
                title: "允许插件访问新域名？",
                message: "插件「\(pluginName)」请求访问未声明的域名：\n\(host)\n\n部分站点会定期更换域名或使用独立接口/图床域名，确认信任后可加入该插件的域名权限。",
                preferredStyle: .alert
            )
            var resumed = false
            func finish(_ d: Decision) {
                guard !resumed else { return }
                resumed = true
                cont.resume(returning: d)
            }
            if let wildcard {
                alert.addAction(UIAlertAction(title: "允许 \(wildcard)（含子域名）", style: .default) { _ in
                    finish(.allowWildcard)
                })
                alert.addAction(UIAlertAction(title: "仅允许 \(host)", style: .default) { _ in
                    finish(.allowHost)
                })
            } else {
                alert.addAction(UIAlertAction(title: "允许 \(host)", style: .default) { _ in
                    finish(.allowHost)
                })
            }
            alert.addAction(UIAlertAction(title: "拒绝", style: .cancel) { _ in
                finish(.deny)
            })
            presenter.present(alert, animated: true)
        }
    }
}
