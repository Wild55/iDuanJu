import Foundation
import CommonCrypto
import Compression
import CryptoKit
import Security
import zlib

/// Regex "all in one" match (`:regex` list rules): group texts, `$0` = whole match.
struct LegadoGroups { var groups: [String] }

/// State shared by one operation (search / 详情 / 目录 / 正文): variables from `@put`, the book, the JS engine.
/// `java.put` / `java.get` variables, persisted like Legado's book / source variables.
enum LegadoVars {
    private static let lock = NSLock()
    private static let key = "stv.legado.vars"
    nonisolated(unsafe) private static var cache: [String: [String: String]]?

    private static func load() -> [String: [String: String]] {
        if let c = cache { return c }
        let c = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]]) ?? [:]
        cache = c
        return c
    }
    static func get(_ scope: String, _ k: String) -> String? { lock.lock(); defer { lock.unlock() }; return load()[scope]?[k] }
    static func update(_ scope: String, _ k: String, _ transform: (String?) -> String) {
        lock.lock(); defer { lock.unlock() }
        var all = load(); let old = all[scope]?[k]; let value = transform(old)
        guard old != value else { return }
        all[scope, default: [:]][k] = value; cache = all
        UserDefaults.standard.set(all, forKey: key)
    }
    static func put(_ scope: String, _ k: String, _ v: String) {
        lock.lock(); defer { lock.unlock() }
        var all = load()
        all[scope, default: [:]][k] = v
        cache = all
        UserDefaults.standard.set(all, forKey: key)
    }

    static func reloadFromDefaults() {
        lock.lock(); defer { lock.unlock() }
        cache = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]]) ?? [:]
    }

    static func mergeAll(_ incoming: [String: [String: String]]) {
        guard !incoming.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var all = load()
        for (scope, map) in incoming {
            var cur = all[scope] ?? [:]
            for (k, v) in map where !v.isEmpty { cur[k] = v }
            all[scope] = cur
        }
        cache = all
        UserDefaults.standard.set(all, forKey: key)
    }
}

final class LegadoContext {
    let source: LegadoSource
    /// Operation-local values (`@put` inside one rule run) — `java.put` also persists them.
    var vars: [String: String] = [:]
    private var inHeaders = false
    /// Login page actions may open the in-app browser; normal operations may not.
    var interactive = false
    /// Jsoup handles for scripts (`org.jsoup.Jsoup.parse`, `java.getElement`): index into this table.
    private var jsNodes: [LegadoNode] = []
    private func handle(_ n: LegadoNode) -> Int { jsNodes.append(n); return jsNodes.count - 1 }
    private func nodes(_ v: Any?) -> [LegadoNode] { ((v as? [Any]) ?? []).compactMap { ($0 as? Int).flatMap { jsNodes.indices.contains($0) ? jsNodes[$0] : nil } } }
    private var sourceScope: String { "s|" + source.bookSourceUrl }
    private var bookScope: String? { (book["bookUrl"] as? String).flatMap { $0.isEmpty ? nil : "b|" + source.bookSourceUrl + "|" + $0 } }

    func putVar(_ k: String, _ v: String) {
        vars[k] = v
        LegadoVars.put(bookScope ?? sourceScope, k, v)
    }

    func getVar(_ k: String) -> String {
        vars[k] ?? bookScope.flatMap { LegadoVars.get($0, k) } ?? LegadoVars.get(sourceScope, k) ?? ""
    }
    var book: [String: Any] = [:]
    /// Raw body of the page being parsed (Legado's JS `src`).
    var src: String?
    var chapter: [String: Any]?
    var nextChapterURL:String?
    var rssArticle:[String:Any]?
    var batch: LegadoBatchContext?
    private var ttfHandles: [Int: LegadoTTF] = [:]
    private static let ttfLock = NSLock()
    nonisolated(unsafe) private static var ttfCache: [String: LegadoTTF] = [:]
    nonisolated(unsafe) private static var ttfNextId = 1
    private static let namedLockGuard = NSLock()
    nonisolated(unsafe) private static var namedLocks: [String: NSRecursiveLock] = [:]
    private var heldLocks: [NSRecursiveLock] = []
    var key: String?
    var page: Int?
    var log: [String] = []
    let js = LegadoJS()
    fileprivate var stack: [LegadoAnalyzer] = []

    private func registerTTF(_ ttf: LegadoTTF) -> Int {
        Self.ttfLock.lock(); let id = Self.ttfNextId; Self.ttfNextId += 1; Self.ttfLock.unlock()
        ttfHandles[id] = ttf
        return id
    }

    init(source: LegadoSource) {
        self.source = source
        js.jsLib = source.jsLib
        js.handler = { [unowned self] name, args in try self.host(name, args as? [String: Any] ?? [:]) }
    }

    var sourceJSON: [String: Any] {
        // Scripts read these (乐读 evals its bookSourceComment; others read header / loginUrl).
        ["bookSourceUrl": source.bookSourceUrl, "bookSourceName": source.bookSourceName, "bookSourceGroup": source.bookSourceGroup ?? "",
            "bookSourceComment": source.bookSourceComment ?? "", "header": source.header ?? "", "loginUrl": source.loginUrl ?? "",
            "searchUrl": source.searchUrl ?? "", "exploreUrl": source.exploreUrl ?? "", "bookSourceType": source.bookSourceType ?? 0]
    }

    private func host(_ name: String, _ a: [String: Any]) throws -> Any? {
        func s(_ k: String) -> String { a[k] as? String ?? "" }
        switch name {
        case "sourceInfoSave":
            func values(_ raw: String) -> [String: String] {
                ((try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]).mapValues { LegadoAnalyzer.textOf($0) }
            }
            LegadoClient.mergeExploreInfo(source, initial: values(s("initial")), changed: values(s("value"))); return nil
        case "ajax":
            let u = s("url")
            let timeout = a["timeout"] as? Double
            let eff = (timeout != nil && timeout! > 0 && !u.contains(",{")) ? "\(u),{\"timeout\":\(Int(timeout!))}" : u
            let r = try LegadoURL.request(eff, ctx: self, base: source.bookSourceUrl)
            return try r.fetch(source: source).text
        case "ajaxAll":
            let urls = (a["urls"] as? [Any] ?? []).map { "\($0)" }
            let timeout = a["timeout"] as? Double
            let skipRate = a["skipRateLimit"] as? Bool ?? false
            var results = [[String: Any]](repeating: [:], count: urls.count)
            let resLock = NSLock()
            DispatchQueue.concurrentPerform(iterations: urls.count) { idx in
                let u = urls[idx]
                let item: [String: Any]
                do {
                    let eff = (timeout != nil && timeout! > 0 && !u.contains(",{")) ? "\(u),{\"timeout\":\(Int(timeout!))}" : u
                    let subCtx = LegadoContext(source: self.source); subCtx.key = self.key; subCtx.page = self.page
                    let req = try LegadoURL.request(eff, ctx: subCtx, base: self.source.bookSourceUrl)
                    let resp = try req.fetch(source: self.source, allowHTTPError: true, skipRateLimit: skipRate)
                    item = ["body": resp.text, "status": resp.status, "url": resp.url.absoluteString, "headers": resp.headers]
                } catch {
                    item = ["body": "", "status": 500, "url": u, "error": error.localizedDescription]
                }
                resLock.lock(); results[idx] = item; resLock.unlock()
            }
            return results
        case "resolveUrl":
            return LegadoURL.absolute(s("url"), base: s("base").isEmpty ? source.bookSourceUrl : s("base"))
        case "connect":
            var r = try LegadoURL.request(s("url"), ctx: self, base: source.bookSourceUrl)
            if let m = a["method"] as? String {
                r.request.httpMethod = m.uppercased()
                if r.request.httpMethod == "POST" { r.request.httpBody = Data(s("body").utf8) }
            }
            if let h = a["headers"] as? [String: Any] { for (k, v) in h { r.request.setValue("\(v)", forHTTPHeaderField: k) } }
            if let t = a["timeout"] as? Double, t > 0 { r.request.timeoutInterval = min(max(t / 1000.0, 1), 120) }
            let resp = try r.fetch(source: source, allowHTTPError: true)
            return ["body": resp.text, "status": resp.status, "url": resp.url.absoluteString, "headers": resp.headers, "bytes": LegadoBytes.json(resp.body)]
        case "http.bytes":
            guard let url = URL(string: s("url")), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { throw LegadoError.rule("书源 HTTP 地址无效") }
            var request = URLRequest(url: url, timeoutInterval: 20)
            let method = s("method").uppercased()
            guard ["GET", "POST"].contains(method) else { throw LegadoError.rule("书源 HTTP 方法不支持") }
            request.httpMethod = method
            if method == "POST" { request.httpBody = LegadoBytes.data(a["b"]) }
            if let headers = a["headers"] as? [String: String] { for (k,v) in headers { request.setValue(v, forHTTPHeaderField: k) } }
            let response = try LegadoHTTP.fetch(request, allowHTTPError: true)
            guard response.body.count <= 8 * 1024 * 1024 else { throw LegadoError.rule("书源响应过大") }
            return ["status": response.status, "headers": response.headers, "b": LegadoBytes.json(response.body)]
        case "random.bytes":
            let n = a["n"] as? Int ?? -1
            guard (0...8192).contains(n) else { throw LegadoError.rule("随机字节长度无效") }
            var bytes = [UInt8](repeating: 0, count: n)
            if n > 0 { guard SecRandomCopyBytes(kSecRandomDefault, n, &bytes) == errSecSuccess else { throw LegadoError.rule("随机数生成失败") } }
            return LegadoBytes.json(Data(bytes))
        case "gzip": return LegadoBytes.json(try LegadoBytes.gzip(LegadoBytes.data(a["b"]), encode: a["encode"] as? Bool == true))
        case "putVar": putVar(s("k"), s("v")); return nil
        case "getVar": return getVar(s("k"))
        case "sourceGet": return LegadoVars.get(sourceScope, s("k")) ?? ""
        case "sourcePut": LegadoVars.put(sourceScope, s("k"), s("v")); return s("v")
        case "getString", "getStringList":
            guard let cur = stack.last else { return name == "getString" ? "" : [] }
            let an = a["content"] is String ? LegadoAnalyzer(s("content"), baseURL: cur.baseURL, ctx: self) : cur
            return name == "getString" ? try an.string(s("rule")) : try an.strings(s("rule"))
        case "setContent":
            if let cur = stack.last { cur.setContent(s("content"), base: a["base"] as? String) }
            return nil
        case "b64d":
            var t = s("s")
            t = t.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while t.count % 4 != 0 { t += "=" }
            guard let d = Data(base64Encoded: t, options: .ignoreUnknownCharacters) else { return "" }
            return String(data: d, encoding: LegadoHTTP.encoding(a["cs"] as? String) ?? .utf8) ?? String(decoding: d, as: UTF8.self)
        case "b64e": return Data(s("s").utf8).base64EncodedString()
        case "md5": return LegadoJS.md5(s("s"))
        case "encodeURI": return LegadoHTTP.percentEncode(s("s"), charset: a["cs"] as? String)
        case "htmlFormat": return LegadoContent.text(fromHTML: s("s"))
        case "log":
            let msg = s("s")
            log.append(msg)
            LegadoTools.emitDebug("log", msg)
            return nil
        case "hmac":
            return LegadoBytes.json(LegadoBytes.hmac(alg: s("alg"), key: LegadoBytes.data(a["key"]), data: LegadoBytes.data(a["b"])))
        case "sign.sign":
            return LegadoBytes.json(try LegadoBytes.rsaSign(alg: s("alg"), key: LegadoBytes.data(a["priv"]), data: LegadoBytes.data(a["b"])))
        case "sign.verify":
            return try LegadoBytes.rsaVerify(alg: s("alg"), key: LegadoBytes.data(a["pub"]), data: LegadoBytes.data(a["b"]), signature: LegadoBytes.data(a["sig"]))
        case "toNumChapter":
            return LegadoFiles.toNumChapter(s("s"))
        case "ttf.load":
            let useCache = a["cache"] as? Bool ?? true
            let b64 = s("b64"), srcArg = s("src")
            let cacheKey: String? = !b64.isEmpty ? "b64:" + LegadoJS.md5(b64) : (!srcArg.isEmpty ? "src:" + srcArg : nil)
            if useCache, let k = cacheKey {
                Self.ttfLock.lock(); let hit = Self.ttfCache[k]; Self.ttfLock.unlock()
                if let hit { return registerTTF(hit) }
            }
            let rawData: Data
            if !b64.isEmpty {
                let clean = (b64.components(separatedBy: "base64,").last ?? b64).filter { !$0.isWhitespace }
                rawData = Data(base64Encoded: clean) ?? Data()
            } else if a["b"] is [Any] {
                rawData = LegadoBytes.data(a["b"])
            } else if srcArg.lowercased().hasPrefix("http://") || srcArg.lowercased().hasPrefix("https://") {
                rawData = try LegadoFiles.fetchCached(srcArg, ctx: self, saveTimeSec: 3600)
            } else {
                let clean = (srcArg.components(separatedBy: "base64,").last ?? srcArg).filter { !$0.isWhitespace }
                rawData = Data(base64Encoded: clean) ?? Data()
            }
            let ttf = LegadoTTF(rawData)
            if useCache, let k = cacheKey { Self.ttfLock.lock(); Self.ttfCache[k] = ttf; Self.ttfLock.unlock() }
            return registerTTF(ttf)
        case "ttf.glyfIdByUni": return ttfHandles[a["id"] as? Int ?? -1]?.getGlyfIdByUnicode(UInt32(max(0, a["u"] as? Int ?? 0))) ?? 0
        case "ttf.uniByGlyfId": return Int(ttfHandles[a["id"] as? Int ?? -1]?.getUnicodeByGlyfId(a["g"] as? Int ?? 0) ?? 0)
        case "ttf.glyfById": return ttfHandles[a["id"] as? Int ?? -1]?.getGlyfById(a["g"] as? Int ?? 0)
        case "ttf.glyfByUni": return ttfHandles[a["id"] as? Int ?? -1]?.getGlyfByUnicode(UInt32(max(0, a["u"] as? Int ?? 0)))
        case "ttf.uniByGlyf": return Int(ttfHandles[a["id"] as? Int ?? -1]?.getUnicodeByGlyf(s("g")) ?? 0)
        case "ttf.codeByGlyf": return ttfHandles[a["id"] as? Int ?? -1]?.getCodeByGlyf(s("g")) ?? ""
        case "ttf.replace":
            return LegadoTTF.replaceFont(s("text"), errorFont: ttfHandles[a["err"] as? Int ?? -1], correctFont: ttfHandles[a["ok"] as? Int ?? -1], filter: a["filter"] as? Bool ?? false)
        case "file.importScript": return try LegadoFiles.importScript(s("path"), ctx: self)
        case "file.cacheFile": return try LegadoFiles.cacheFile(s("url"), ctx: self, saveTimeSec: a["sec"] as? Int ?? 0)
        case "file.downloadFile": return try LegadoFiles.downloadFile(s("url"), ctx: self)
        case "file.read": return LegadoFiles.readFile(sourceID: source.bookSourceUrl, path: s("path")).map(LegadoBytes.json)
        case "file.readTxt": return LegadoFiles.readTxtFile(sourceID: source.bookSourceUrl, path: s("path"), charset: a["cs"] as? String)
        case "file.delete": return LegadoFiles.deleteFile(sourceID: source.bookSourceUrl, path: s("path"))
        case "file.exists": return (try? LegadoFiles.safeURL(sourceID: source.bookSourceUrl, relPath: s("path"))).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        case "file.unzip": return try LegadoFiles.unzipFile(sourceID: source.bookSourceUrl, zipPath: s("path"))
        case "file.zipStr":
            guard let d = try LegadoFiles.getZipEntryBytes(s("url"), entryPath: s("path"), ctx: self) else { return "" }
            return String(data: d, encoding: LegadoHTTP.encoding(a["cs"] as? String) ?? .utf8) ?? String(decoding: d, as: UTF8.self)
        case "file.zipBytes":
            return try LegadoFiles.getZipEntryBytes(s("url"), entryPath: s("path"), ctx: self).map(LegadoBytes.json)
        case "file.txtInFolder": return LegadoFiles.getTxtInFolder(sourceID: source.bookSourceUrl, relDir: s("path"))
        case "lock.acquire":
            let k = source.bookSourceUrl + "|" + s("k")
            Self.namedLockGuard.lock()
            let nl = Self.namedLocks[k] ?? { let l = NSRecursiveLock(); Self.namedLocks[k] = l; return l }()
            Self.namedLockGuard.unlock()
            nl.lock()
            heldLocks.append(nl)
            return true
        case "lock.release":
            let k = source.bookSourceUrl + "|" + s("k")
            Self.namedLockGuard.lock(); let nl = Self.namedLocks[k]; Self.namedLockGuard.unlock()
            if let nl, let idx = heldLocks.lastIndex(where: { $0 === nl }) {
                nl.unlock(); heldLocks.remove(at: idx)
            }
            return true
        case "tick": return LegadoRateLimit.tick(source.bookSourceUrl, s("name"))
        case "source.putConcurrent": LegadoRateLimit.putOverride(source.bookSourceUrl, s("v")); return true
        case "refresh": return true
        case "batch.cacheContent":
            return batch?.put(chapterURL: s("chapter"), index: a["index"] as? Int ?? -1, content: s("content")) ?? false
            // Byte arrays travel as JSON number arrays (signed, like Java byte[]).
        case "bytes.enc": return LegadoBytes.json(s("s").data(using: LegadoHTTP.encoding(a["cs"] as? String) ?? .utf8) ?? Data())
        case "bytes.dec":
            let d = LegadoBytes.data(a["b"])
            return String(data: d, encoding: LegadoHTTP.encoding(a["cs"] as? String) ?? .utf8) ?? String(decoding: d, as: UTF8.self)
        case "b64.dec":
            var t = s("s").replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            t = t.filter { !$0.isWhitespace }
            while t.count % 4 != 0 { t += "=" }
            return LegadoBytes.json(Data(base64Encoded: t) ?? Data())
        case "b64.enc": return LegadoBytes.data(a["b"]).base64EncodedString()
        case "hex.dec":
            let h = Array(s("s").utf8)
            var d = Data()
            var i = 0
            while i + 1 < h.count { if let v = UInt8(String(decoding: h[i...i + 1], as: UTF8.self), radix: 16) { d.append(v) }; i += 2 }
            return LegadoBytes.json(d)
        case "hex.enc": return LegadoBytes.data(a["b"]).map { String(format: "%02x", $0) }.joined()
        case "digest":
            let d = LegadoBytes.data(a["b"])
            switch s("alg").uppercased().replacingOccurrences(of: "-", with: "") {
            case "SHA1": return LegadoBytes.json(Data(Insecure.SHA1.hash(data: d)))
            case "SHA256": return LegadoBytes.json(Data(SHA256.hash(data: d)))
            case "SHA512": return LegadoBytes.json(Data(SHA512.hash(data: d)))
            default: return LegadoBytes.json(Data(Insecure.MD5.hash(data: d)))
            }
        case "cipher":
            return LegadoBytes.json(try LegadoBytes.cipher(s("t"), encrypt: (a["mode"] as? Int) == 1, key: LegadoBytes.data(a["key"]),
                    iv: a["iv"].map(LegadoBytes.data), data: LegadoBytes.data(a["b"])))
        case "rsa.dec":
            if a["priv"] is [Any], let k = a["priv"], !LegadoBytes.data(k).isEmpty {
                return LegadoBytes.json(try LegadoBytes.rsaPrivateDecrypt(key: LegadoBytes.data(k), data: LegadoBytes.data(a["b"])))
            }
            return LegadoBytes.json(try LegadoBytes.rsaPublicDecrypt(key: LegadoBytes.data(a["key"]), data: LegadoBytes.data(a["b"])))
        case "rsa.enc": return LegadoBytes.json(try LegadoBytes.rsaPublicEncrypt(key: LegadoBytes.data(a["key"]), data: LegadoBytes.data(a["b"])))
        case "inflate": return LegadoBytes.json(try LegadoBytes.inflate(LegadoBytes.data(a["b"]), raw: a["nowrap"] as? Bool ?? false))
        case "jsoup.parse": return handle(LegadoDoc(s("html")).node)
        case "jsoup.select":
            let hits = nodes(a["h"]).flatMap { $0.css(s("q")) }
            return (a["first"] as? Bool == true ? Array(hits.prefix(1)) : hits).map(handle)
        case "jsoup.children": return nodes(a["h"]).flatMap(\.children).map(handle)
        case "jsoup.rule":
            guard let cur = stack.last else { return [] }
            return try cur.elements(s("rule")).compactMap { $0 as? LegadoNode }.map(handle)
        case "jsoup.text": return nodes(a["h"]).map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
        case "jsoup.ownText": return nodes(a["h"]).map(\.ownText).joined(separator: " ")
        case "jsoup.textNodes": return nodes(a["h"]).flatMap(\.textNodes)
        case "jsoup.attr":
            var k = s("k"); let abs = k.hasPrefix("abs:"); if abs { k.removeFirst(4) }
            let v = nodes(a["h"]).map { $0.attr(k) }.first { !$0.isEmpty } ?? ""
            return abs ? LegadoURL.absolute(v, base: stack.last?.baseURL ?? source.bookSourceUrl) : v
        case "jsoup.html": return nodes(a["h"]).map { $0.html(outer: false) }.joined(separator: "\n")
        case "jsoup.outer": return nodes(a["h"]).map { $0.html(outer: true) }.joined(separator: "\n")
        case "ua": return LegadoHTTP.userAgent
        case "convert": return s("s").applyingTransform(StringTransform(rawValue: s("to")), reverse: false) ?? s("s")
        case "uuid": return UUID().uuidString.lowercased()
        case "cookieRemove":
            if let u = URL(string: LegadoURL.absolute(s("url"), base: source.bookSourceUrl)) {
                LegadoCookies.remove(for: u)
            }
            return nil
        case "cookieSet":
            if let u = URL(string: LegadoURL.absolute(s("url"), base: source.bookSourceUrl)) {
                LegadoCookies.setManual(s("c"), for: u)
            }
            return nil
        case "loginInfo":
            let m = LegadoSourceState.loginInfo(source.bookSourceUrl)
            return m.isEmpty ? "" : String(decoding: (try? JSONSerialization.data(withJSONObject: m)) ?? Data(), as: UTF8.self)
        case "putLoginInfo":
            let t = s("v")
            if let d = t.data(using: .utf8), let m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                LegadoSourceState.setLoginInfo(source.bookSourceUrl, m.mapValues { "\($0)" })
            } else { LegadoSourceState.set(source.bookSourceUrl, "loginInfo", t.isEmpty ? nil : t) }
            return nil
        case "loginHeader": return LegadoSourceState.get(source.bookSourceUrl, "loginHeader") ?? ""
        case "putLoginHeader": LegadoSourceState.set(source.bookSourceUrl, "loginHeader", s("v").isEmpty ? nil : s("v")); return nil
        case "cacheGet": return LegadoSourceState.cacheGet(source.bookSourceUrl, s("k"))
        case "cachePut": LegadoSourceState.cachePut(source.bookSourceUrl, s("k"), a["v"] as? String, seconds: (a["sec"] as? Double) ?? 0); return nil
        case "webView":
            let rawUrl = (a["url"] as? String).flatMap { $0.isEmpty ? nil : LegadoURL.absolute($0, base: source.bookSourceUrl) } ?? source.bookSourceUrl
            let srcRegex = (a["sourceRegex"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let ovRegex = (a["overrideUrlRegex"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if srcRegex != nil || ovRegex != nil {
                guard let u = URL(string: rawUrl) else { throw LegadoError.rule("WebView 网址无效") }
                let hdrs = (try? LegadoURL.headers(ctx: self)) ?? [:]
                return try LegadoBackstage.load(LegadoBackstageRequest(url: u, headers: hdrs, javaScript: a["js"] as? String, sourceRegex: srcRegex, delayMs: 0, timeout: 30, html: a["html"] as? String, overrideUrlRegex: ovRegex, useCookies: source.cookieJarEnabled)).text
            }
            return try LegadoWebView.run(html: a["html"] as? String, url: rawUrl, js: a["js"] as? String)
        case "browser":
            // Only from the login page: during 搜书 / 阅读 several sources run at once and a browser would block them.
            guard interactive else { throw LegadoError.rule("这个操作需要在书源的「登录」页里进行") }
            let u = URL(string: LegadoURL.absolute(s("url"), base: source.bookSourceUrl))
            let title = s("title").isEmpty ? source.bookSourceName : s("title")
            let sourceUA = (try? LegadoURL.headers(ctx: self))?.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
            if a["wait"] as? Bool == true {
                LegadoBrowser.openBlocking(url: u, html: nil, title: title, sourceURL: source.bookSourceUrl, userAgent: sourceUA)
                return (try? u.map { try LegadoHTTP.fetch(URLRequest(url: $0)).text }) ?? ""
            }
            Task { @MainActor in await LegadoBrowser.open(url: u, html: nil, title: title, sourceURL: self.source.bookSourceUrl, userAgent: sourceUA) }
            return nil
        case "headers":
            // Guard against a header script that itself calls getHeaderMap().
            if inHeaders { return [:] }
            inHeaders = true; defer { inHeaders = false }
            return (try? LegadoURL.headers(ctx: self)) ?? [:]
        case "androidId": return String(LegadoJS.md5(source.bookSourceUrl).prefix(16))
        case "cookie":
            guard let u = URL(string: LegadoURL.absolute(s("url"), base: source.bookSourceUrl)) else { return "" }
            let raw = LegadoCookies.cookieHeader(for: u) ?? ""
            if let k = a["k"] as? String, !k.isEmpty {
                for part in raw.split(separator: ";") {
                    let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if kv.count == 2 && kv[0] == k { return kv[1] }
                }
                return ""
            }
            return raw
        default: return nil
        }
    }

    /// JS with Legado's globals.
    func evalJS(_ code: String, result: Any?, baseURL: String, extra: [String: Any] = [:]) throws -> Any? {
        var b: [String: Any] = ["baseUrl": baseURL, "source": sourceJSON, "book": book]
        b["result"] = LegadoAnalyzer.jsonable(result)
        b["infoMap"] = LegadoClient.exploreInfo(source)
        // Legado's `src` is the analyzer content: the item for item rules, the raw body for page rules.
        if let cur = stack.last { b["src"] = LegadoAnalyzer.jsonable(cur.content) } else if let src { b["src"] = src }
        var code = code
        // Upstream JSONPath JSON containers stringify as JSON, while keeping property access.
        let isNodeList=(result as? [Any]).map{ !$0.isEmpty && $0.allSatisfy{$0 is LegadoNode} } ?? false
        if result is [String:Any] || ((result is [Any]) && !isNodeList) {
            code = "if(result && typeof result==='object' && !Object.prototype.hasOwnProperty.call(result,'toString')){Object.defineProperty(result,'toString',{value:function(){return JSON.stringify(this)},enumerable:false,configurable:true})};\n" + code
        }
        if let list = result as? [Any], !list.isEmpty, list.allSatisfy({ $0 is LegadoNode }) {
            b["__resultNodes"] = list.map { handle($0 as! LegadoNode) }
            code = "result = __nodeList(__resultNodes);\n" + code
        }
        if let key { b["key"] = key }
        if let page { b["page"] = page }
        b["rssArticle"] = rssArticle.map{$0 as Any} ?? NSNull()
        b["nextChapterUrl"] = nextChapterURL.map{$0 as Any} ?? NSNull()
        b["chapter"] = chapter.map{$0 as Any} ?? NSNull()
        b["title"] = chapter?["title"] ?? NSNull()
        for (k, v) in extra { b[k] = v }
        defer {
            for l in heldLocks.reversed() { l.unlock() }
            heldLocks.removeAll()
        }
        return try js.eval(code, b)
    }
}

/// Legado's AnalyzeRule: evaluates list / string rules on HTML, JSON, regex groups or plain text.
final class LegadoAnalyzer {
    let ctx: LegadoContext
    private(set) var content: Any
    private(set) var baseURL: String
    private var parsedDoc: LegadoNode?
    private var parsedJSON: Any??

    init(_ content: Any, baseURL: String, ctx: LegadoContext) {
        self.content = content
        self.baseURL = baseURL
        self.ctx = ctx
    }

    func setContent(_ c: Any, base: String? = nil) {
        content = c
        parsedDoc = nil
        parsedJSON = nil
        if let base { baseURL = base }
    }

    // MARK: Public API

    func elements(_ rule0: String) throws -> [Any] {
        var rule = rule0.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.isEmpty else { return [] }
        var reverse = false
        if rule.hasPrefix("-") { reverse = true; rule.removeFirst() } else if rule.hasPrefix("+") { rule.removeFirst() }
        ctx.stack.append(self); defer { ctx.stack.removeLast() }
        rule = try applyPutGet(rule)
        var cur: Any = content
        for seg in Self.jsSegments(rule) {
            switch seg {
            case .js(let code): cur = try ctx.evalJS(try fillJS(code), result: cur, baseURL: baseURL) ?? NSNull()
            case .rule(let r):
                let target = LegadoAnalyzer(cur, baseURL: baseURL, ctx: ctx)
                cur = try target.listCombined(r)
            }
        }
        var list = Self.asList(cur, parseJSON: true)
        if reverse { list.reverse() }
        return list
    }

    func string(_ rule0: String) throws -> String {
        try strings(rule0, textForJS: true).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `textForJS`: Legado's getString hands each `@js:` step a String (several matches joined by newlines),
    /// so `result.replace(...)` works; getStringList hands it the list.
    func strings(_ rule0: String, textForJS: Bool = false) throws -> [String] {
        var rule = rule0.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.isEmpty else { return [] }
        // A rule that is only `@get:{k}` is the stored value itself.
        if let m = rule.range(of: #"^@get:\{([^}]+)\}$"#, options: .regularExpression) {
            return [ctx.getVar(String(rule[m].dropFirst(6).dropLast()))]
        }
        ctx.stack.append(self); defer { ctx.stack.removeLast() }
        rule = try applyPutGet(rule)
        var cur: Any = content
        var touched = false
        for seg in Self.jsSegments(rule) {
            switch seg {
            case .js(let code): cur = try ctx.evalJS(try fillJS(code), result: !touched || !textForJS ? cur : Self.textOf(cur), baseURL: baseURL) ?? ""
            case .rule(let r):
                let target = LegadoAnalyzer(cur, baseURL: baseURL, ctx: ctx)
                cur = try target.stringsCombined(r)
            }
            touched = true
        }
        if let a = cur as? [String] { return a }
        if let a = cur as? [Any] { return a.map(Self.textOf) }
        return [Self.textOf(cur)]
    }

    // MARK: Combinators (&& || %%) and replacement (##)

    private func listCombined(_ rule: String) throws -> [Any] {
        let (parts, op) = Self.splitTop(rule)
        if parts.count == 1 { return try listSingle(parts[0]) }
        var results: [[Any]] = []
        for p in parts {
            let r = try listSingle(p)
            if op == "||" && !r.isEmpty { return r }
            results.append(r)
        }
        if op == "%%" {
            var out: [Any] = []
            for i in 0..<(results.map(\.count).max() ?? 0) { for r in results where i < r.count { out.append(r[i]) } }
            return out
        }
        return results.flatMap { $0 }
    }

    private func stringsCombined(_ rule: String) throws -> [String] {
        if Self.isTemplate(rule) {
            let (main, regex, repl, firstOnly) = Self.splitReplace(rule)
            let t = try template(main)
            return [regex.map { Self.replace(t, $0, repl, firstOnly: firstOnly) } ?? t]
        }
        let (parts, op) = Self.splitTop(rule)
        var results: [[String]] = []
        for p in parts {
            let r = try stringsSingle(p).filter { !$0.isEmpty }
            if op == "||" && !r.isEmpty { return r }
            results.append(r)
        }
        if op == "%%" {
            var out: [String] = []
            for i in 0..<(results.map(\.count).max() ?? 0) { for r in results where i < r.count { out.append(r[i]) } }
            return out
        }
        return results.flatMap { $0 }
    }

    /// `rule##regex##replacement`; with a trailing `###` only the first match is kept, replaced (Legado replaceFirst).
    private static func splitReplace(_ rule: String) -> (String, String?, String, Bool) {
        let parts = rule.components(separatedBy: "##")
        guard parts.count > 1 else { return (rule, nil, "", false) }
        return (parts[0], parts[1], parts.count > 2 ? parts[2] : "", rule.hasSuffix("###"))
    }

    static func replace(_ s: String, _ regex: String, _ repl: String, firstOnly: Bool) -> String {
        guard let re = try? NSRegularExpression(pattern: regex) else { return s.replacingOccurrences(of: regex, with: repl) }
        let r = NSRange(s.startIndex..., in: s)
        if firstOnly {
            guard let m = re.firstMatch(in: s, range: r) else { return "" }
            return re.replacementString(for: m, in: s, offset: 0, template: repl)
        }
        return re.stringByReplacingMatches(in: s, range: r, withTemplate: repl)
    }

    // MARK: Single rules

    private enum Mode { case json, xpath, css, regexAll, jsoup }

    private func mode(_ r: String) -> (Mode, String) {
        if r.hasPrefix("@@") { return (.jsoup, String(r.dropFirst(2))) }
        if r.lowercased().hasPrefix("@xpath:") { return (.xpath, String(r.dropFirst(7))) }
        if r.lowercased().hasPrefix("@json:") { return (.json, String(r.dropFirst(6))) }
        if r.lowercased().hasPrefix("@css:") { return (.css, String(r.dropFirst(5))) }
        if r.hasPrefix(":") { return (.regexAll, String(r.dropFirst())) }
        if r.hasPrefix("$.") || r.hasPrefix("$[") || (json != nil && !(content is LegadoNode)) { return (.json, r) }
        if r.hasPrefix("/") { return (.xpath, r) }
        return (.jsoup, r)
    }

    private func listSingle(_ r0: String) throws -> [Any] {
        let (r, regex, repl, first) = Self.splitReplace(r0)
        let (m, rule) = mode(r)
        _ = (regex, repl, first)
        switch m {
        case .regexAll:
            guard let re = try? NSRegularExpression(pattern: rule) else { throw LegadoError.rule("正则 \(rule)") }
            let s = Self.textOf(content)
            return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { mt in
                LegadoGroups(groups: (0..<mt.numberOfRanges).map { Range(mt.range(at: $0), in: s).map { String(s[$0]) } ?? "" })
            }
        case .json:
            guard let j = json else { return [] }
            let r = LegadoJSONPath.read(j, rule)
            if r.count == 1, let a = r[0] as? [Any] { return a }
            return r
        case .xpath:
            return doc.xpathRaw(scopedXPath(rule)).nodes.filter(\.isElement)
        case .css:
            let (sel, _) = Self.splitCSSAttr(rule, forList: true)
            return doc.css(sel)
        case .jsoup:
            var nodes = [doc]
            for seg in Self.splitAt(rule) { nodes = Self.select(seg, nodes) }
            return nodes
        }
    }

    private func stringsSingle(_ r0: String) throws -> [String] {
        let (r1, regex, repl, firstOnly) = Self.splitReplace(r0)
        let r = r1.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [String]
        if let g = content as? LegadoGroups {
            out = [Self.groupRef(r, g)]
        } else if r.isEmpty {
            out = [Self.textOf(content)]
        } else {
            let (m, rule) = mode(r)
            switch m {
            case .regexAll:
                out = try listSingle(r).compactMap { ($0 as? LegadoGroups)?.groups.first }
            case .json:
                if rule.contains("{$.") { out = [jsonTemplate(rule)] }
                else if let j = json { out = LegadoJSONPath.read(j, rule).flatMap { ($0 as? [Any]) ?? [$0] }.map(LegadoJSONPath.text) }
                else { out = [] }
            case .xpath:
                let (nodes, scalar) = doc.xpathRaw(scopedXPath(rule))
                out = scalar.map { [$0] } ?? nodes.map(\.stringValue)
            case .css:
                let (sel, attr) = Self.splitCSSAttr(rule, forList: false)
                out = Self.values(doc.css(sel), attr ?? "text")
            case .jsoup:
                var segs = Self.splitAt(rule)
                guard !segs.isEmpty else { out = [Self.textOf(content)]; break }
                // `@onclick`: an empty selector before `@` is the current element, the rest its attribute.
                let attr = segs.count > 1 || rule.hasPrefix("@") || Self.attributeNames.contains(segs[0]) ? segs.removeLast() : "text"
                var nodes = [doc]
                for seg in segs { nodes = Self.select(seg, nodes) }
                out = Self.values(nodes, attr)
            }
        }
        if let regex { out = out.map { Self.replace($0, regex, repl, firstOnly: firstOnly) } }
        return out
    }

    // MARK: Templates and variables

    private static func isTemplate(_ r: String) -> Bool { r.contains("{{") && r.contains("}}") }

    /// `text {{rule or js}} text`.
    private func template(_ r: String) throws -> String {
        var out = "", rest = Substring(r)
        while let open = rest.range(of: "{{"), let close = rest.range(of: "}}", range: open.upperBound..<rest.endIndex) {
            out += rest[..<open.lowerBound]
            let inner = String(rest[open.upperBound..<close.lowerBound])
            let ruleLike = inner.hasPrefix("@@") || inner.hasPrefix("@css:") || inner.lowercased().hasPrefix("@xpath:") || inner.hasPrefix("@json:")
            || inner.hasPrefix("$.") || inner.hasPrefix("//")
            if ruleLike { out += try string(inner) }
            else { out += Self.textOf(try ctx.evalJS(inner, result: Self.textOf(content), baseURL: baseURL) ?? "") }
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    /// `{{rule}}` inside `<js>` / `@js:` code is replaced with the value from the current item before running.
    private func fillJS(_ code: String) throws -> String {
        guard code.contains("{{") else { return code }
        var out = "", rest = Substring(code)
        while let open = rest.range(of: "{{"), let close = rest.range(of: "}}", range: open.upperBound..<rest.endIndex) {
            out += rest[..<open.lowerBound]
            let inner = String(rest[open.upperBound..<close.lowerBound])
            let ruleLike = inner.hasPrefix("@@") || inner.hasPrefix("@css:") || inner.lowercased().hasPrefix("@xpath:") || inner.hasPrefix("@json:")
            || inner.hasPrefix("$.") || inner.hasPrefix("//")
            out += ruleLike ? try string(inner) : "{{" + inner + "}}"
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    private func jsonTemplate(_ r: String) -> String {
        guard let j = json, let re = try? NSRegularExpression(pattern: #"\{(\$\.[^{}]+)\}"#) else { return r }
        var out = r
        for m in re.matches(in: r, range: NSRange(r.startIndex..., in: r)).reversed() {
            guard let whole = Range(m.range, in: out), let p = Range(m.range(at: 1), in: r) else { continue }
            out.replaceSubrange(whole, with: LegadoJSONPath.read(j, String(r[p])).map(LegadoJSONPath.text).joined(separator: ","))
        }
        return out
    }

    /// `@put:{k:rule}` stores values; `@get:{k}` substitutes them.
    private func applyPutGet(_ r0: String) throws -> String {
        var r = r0
        while let p = r.range(of: "@put:{"), let end = r.range(of: "}", range: p.upperBound..<r.endIndex) {
            let body = "{" + r[p.upperBound..<end.lowerBound] + "}"
            r.removeSubrange(p.lowerBound..<end.upperBound)
            if let d = body.data(using: .utf8), let m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                for (k, v) in m { ctx.putVar(k, try string("\(v)")) }
            }
        }
        while let g = r.range(of: "@get:{"), let end = r.range(of: "}", range: g.upperBound..<r.endIndex) {
            let k = String(r[g.upperBound..<end.lowerBound])
            r.replaceSubrange(g.lowerBound..<end.upperBound, with: ctx.getVar(k))
        }
        return r
    }

    private static func groupRef(_ r: String, _ g: LegadoGroups) -> String {
        guard r.contains("$") else { return r }
        var out = r
        for i in stride(from: g.groups.count - 1, through: 0, by: -1) { out = out.replacingOccurrences(of: "$\(i)", with: g.groups[i]) }
        return out
    }

    // MARK: Content forms

    /// Legado (JsoupXpath) roots an item rule at the item: `/a/@href` is its child link and `//p` stays inside it.
    /// libxml2 would read both from the page root, so give them a `.` context when the content is an element.
    private func scopedXPath(_ rule: String) -> String {
        guard let n = content as? LegadoNode, n.isElement, rule.hasPrefix("/") else { return rule }
        return "." + rule
    }

    private var doc: LegadoNode {
        if let n = content as? LegadoNode { return n }
        if let d = parsedDoc { return d }
        let d = LegadoDoc(Self.textOf(content)).node
        parsedDoc = d
        return d
    }

    private var json: Any? {
        if let p = parsedJSON { return p }
        var v: Any?
        switch content {
        case let d as [String: Any]: v = d
        case let a as [Any]: v = a
        case let s as String:
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("{") || t.hasPrefix("[") { v = try? JSONSerialization.jsonObject(with: Data(t.utf8), options: [.fragmentsAllowed]) }
        default: v = nil
        }
        parsedJSON = .some(v)
        return v
    }

    // MARK: Jsoup-style default rules

    static let attributeNames: Set<String> = ["text", "textNodes", "ownText", "html", "all", "href", "src", "content", "value", "title", "alt"]

    /// Splits on `@` outside brackets / parens / quotes.
    static func splitAt(_ r: String) -> [String] {
        var out: [String] = [], cur = "", depth = 0
        var quote: Character?
        for c in r {
            if let q = quote { cur.append(c); if c == q { quote = nil }; continue }
            if c == "'" || c == "\"" { quote = c; cur.append(c); continue }
            if c == "[" || c == "(" { depth += 1 } else if c == "]" || c == ")" { depth -= 1 }
            if c == "@" && depth == 0 { out.append(cur); cur = "" } else { cur.append(c) }
        }
        out.append(cur)
        return out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// `sel@attr` for @css: (the last part is an attribute when it is a bare word).
    static func splitCSSAttr(_ r: String, forList: Bool) -> (String, String?) {
        let parts = splitAt(r)
        guard parts.count > 1, let last = parts.last, last.range(of: #"^[A-Za-z][\w\-:]*$"#, options: .regularExpression) != nil else { return (r, nil) }
        return (parts.dropLast().joined(separator: "@"), last)
    }

    static func values(_ nodes: [LegadoNode], _ attr0: String) -> [String] {
        let attr = attr0.hasPrefix("abs:") ? String(attr0.dropFirst(4)) : attr0
        switch attr {
        case "text": return nodes.map(\.text).filter { !$0.isEmpty }
        case "textNodes": return nodes.map { $0.textNodes.joined(separator: "\n") }.filter { !$0.isEmpty }
        case "ownText": return nodes.map(\.ownText).filter { !$0.isEmpty }
        case "html": return nodes.map { stripScripts($0.html(outer: true)) }
        case "all": return nodes.map { $0.html(outer: true) }
        default: return nodes.map { $0.attr(attr) }.filter { !$0.isEmpty }
        }
    }

    private static func stripScripts(_ h: String) -> String {
        h.replacingOccurrences(of: "<(script|style)[\\s\\S]*?</\\1>", with: "", options: [.regularExpression, .caseInsensitive])
    }

    /// One `@` segment: class.x / id.x / tag.x / text.x / children (+ index) or a CSS selector (+ [index]).
    static func select(_ seg: String, _ parents: [LegadoNode]) -> [LegadoNode] {
        var body = seg, index: String?
        // trailing [..] index (digits, ranges, commas, !)
        if body.hasSuffix("]"), let open = body.lastIndex(of: "["),
        body[body.index(after: open)..<body.index(before: body.endIndex)].allSatisfy({ "0123456789-:,! ".contains($0) }) {
            index = String(body[body.index(after: open)..<body.index(before: body.endIndex)])
            body = String(body[..<open])
        }
        let typed = ["class.", "id.", "tag.", "text."].first { body.hasPrefix($0) }
        var name = body
        if let t = typed { name = String(body.dropFirst(t.count)) }
        // Legado reads a trailing `.N` / `!N` index on every segment, CSS ones too: `a.0`, `.c_value.1`, `li!0`.
        if index == nil, body != "children", !body.hasPrefix("children."), let (rest, spec) = trailingIndex(name) { name = rest; index = spec }
        if typed == nil, body == "children" || body.hasPrefix("children.") {
            if body.hasPrefix("children."), index == nil { index = String(body.dropFirst(9)) }
            return parents.flatMap { pick($0.children, index) }
        }
        return parents.flatMap { p -> [LegadoNode] in
            let found: [LegadoNode]
            switch typed {
            case "class.":
                let want = name.split(separator: " ").map(String.init)
                found = p.selfAndDescendants.filter { n in let c = Set(n.attr("class").split(separator: " ").map(String.init)); return want.allSatisfy(c.contains) }
            case "id.": found = p.selfAndDescendants.filter { $0.attr("id") == name }
            case "tag.": found = p.selfAndDescendants.filter { $0.name == name.lowercased() }
            case "text.": found = p.selfAndDescendants.filter { $0.ownText.contains(name) }
            default: found = p.css(name)
            }
            return pick(found, index)
        }
    }

    /// `name.0` → (`name`, `0`), `name!0:2` → (`name`, `!0:2`); nil when the segment has no index suffix.
    static func trailingIndex(_ s: String) -> (String, String)? {
        var i = s.endIndex
        while i > s.startIndex, "0123456789-:, ".contains(s[s.index(before: i)]) { i = s.index(before: i) }
        guard i > s.startIndex, i < s.endIndex, s[i...].contains(where: \.isNumber) else { return nil }
        let mark = s.index(before: i)
        guard s[mark] == "." || s[mark] == "!", mark > s.startIndex else { return nil }
        return (String(s[..<mark]), (s[mark] == "!" ? "!" : "") + s[i...].trimmingCharacters(in: .whitespaces))
    }

    /// Legado indexes: `0`, `-1`, `1,3`, `1:3` (inclusive), `!0` (exclude).
    static func pick(_ items: [LegadoNode], _ spec: String?) -> [LegadoNode] {
        guard var s = spec?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return items }
        let exclude = s.hasPrefix("!")
        if exclude { s.removeFirst() }
        let n = items.count
        var idx: [Int] = []
        for part in s.split(separator: ",") {
            let p = part.split(separator: ":", omittingEmptySubsequences: false).map { Int($0.trimmingCharacters(in: .whitespaces)) }
            if p.count >= 2 {
                var a = p[0] ?? 0, b = p[1] ?? (n - 1)
                if a < 0 { a += n }; if b < 0 { b += n }
                // Clamp first: on a page with fewer items than the rule expects the range must not be built backwards.
                let lo = max(0, min(a, b)), hi = min(n - 1, max(a, b))
                if lo <= hi { idx += a <= b ? Array(lo...hi) : Array((lo...hi).reversed()) }
            } else if let i = p[0] {
                idx.append(i < 0 ? n + i : i)
            }
        }
        idx = idx.filter { $0 >= 0 && $0 < n }
        if exclude { let ex = Set(idx); return items.indices.filter { !ex.contains($0) }.map { items[$0] } }
        return idx.map { items[$0] }
    }

    // MARK: JS segments

    enum Segment { case rule(String), js(String) }

    /// `rule<js>code</js>rule@js:code` → ordered segments.
    static func jsSegments(_ r: String) -> [Segment] {
        var out: [Segment] = []
        var rest = Substring(r)
        while !rest.isEmpty {
            let tag = rest.range(of: "<js>", options: .caseInsensitive)
            let at = rest.range(of: "@js:", options: .caseInsensitive)
            if let t = tag, at == nil || t.lowerBound < at!.lowerBound {
                let before = rest[..<t.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !before.isEmpty { out.append(.rule(before)) }
                let close = rest.range(of: "</js>", options: .caseInsensitive, range: t.upperBound..<rest.endIndex)
                out.append(.js(String(rest[t.upperBound..<(close?.lowerBound ?? rest.endIndex)])))
                rest = close.map { rest[$0.upperBound...] } ?? ""
            } else if let a = at {
                let before = rest[..<a.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !before.isEmpty { out.append(.rule(before)) }
                out.append(.js(String(rest[a.upperBound...])))
                rest = ""
            } else {
                let r = rest.trimmingCharacters(in: .whitespacesAndNewlines)
                if !r.isEmpty { out.append(.rule(r)) }
                rest = ""
            }
        }
        return out
    }

    /// Top-level `&&`, `||` or `%%` (first one found decides; brackets and quotes respected).
    static func splitTop(_ r: String) -> ([String], String) {
        for op in ["&&", "||", "%%"] {
            var parts: [String] = [], cur = "", depth = 0
            var quote: Character?
            var i = r.startIndex
            while i < r.endIndex {
                let c = r[i]
                if let q = quote { cur.append(c); if c == q { quote = nil }; i = r.index(after: i); continue }
                if c == "'" || c == "\"" { quote = c }
                if "[({".contains(c) { depth += 1 } else if "])}".contains(c) { depth -= 1 }
                if depth == 0, r[i...].hasPrefix(op) { parts.append(cur); cur = ""; i = r.index(i, offsetBy: 2); continue }
                cur.append(c)
                i = r.index(after: i)
            }
            parts.append(cur)
            if parts.count > 1 { return (parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, op) }
        }
        return ([r], "")
    }

    // MARK: Value helpers

    static func textOf(_ v: Any?) -> String {
        switch v {
        case nil: return ""
        case let s as String: return s
        case let n as LegadoNode: return n.html(outer: true)
        case let g as LegadoGroups: return g.groups.first ?? ""
        case let a as [Any]: return a.map { textOf($0) }.joined(separator: "\n")
        default: return LegadoJSONPath.text(v!)
        }
    }

    static func asList(_ v: Any, parseJSON: Bool) -> [Any] {
        switch v {
        case let a as [Any]: return a
        case let s as String:
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if parseJSON, t.hasPrefix("["), let a = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [Any] { return a }
            return t.isEmpty ? [] : [s]
        case is NSNull: return []
        default: return [v]
        }
    }

    /// Value for JS `result` (nodes become their HTML).
    static func jsonable(_ v: Any?) -> Any {
        switch v {
        case nil: return NSNull()
        case let n as LegadoNode: return n.html(outer: true)
        case let g as LegadoGroups: return g.groups
        case let a as [Any]: return a.map { jsonable($0) }
        case let d as [String: Any]: return d
        case let s as String: return s
        case let n as NSNumber: return n
        default: return "\(v!)"
        }
    }
}

// MARK: - URL rules (AnalyzeUrl)

struct LegadoRequest {
    var request: URLRequest
    var charset: String?
    /// Legado `type` option: the rule gets the raw body as hex instead of text.
    var type: String?
    var retry: Int = 0
    var followRedirects: Bool = true
    var webView: Bool = false
    var webJs: String? = nil
    var webViewDelayMs: Int = 0
    var overrideUrlRegex: String? = nil
    var ctx: LegadoContext? = nil

    func fetch(source: LegadoSource? = nil, allowHTTPError: Bool = false, skipRateLimit: Bool = false, contentWebJs: String? = nil, contentSourceRegex: String? = nil) throws -> LegadoResponse {
        let s = source ?? ctx?.source
        let resp: LegadoResponse
        if webView, let u = request.url {
            let hdrs = request.allHTTPHeaderFields ?? [:]
            let bodyStr = request.httpBody.map { String(decoding: $0, as: UTF8.self) }
            resp = try LegadoBackstage.load(LegadoBackstageRequest(
                url: u,
                headers: hdrs,
                javaScript: webJs ?? contentWebJs,
                sourceRegex: contentSourceRegex,
                delayMs: webViewDelayMs,
                timeout: max(12, request.timeoutInterval),
                method: request.httpMethod ?? "GET",
                body: bodyStr,
                overrideUrlRegex: overrideUrlRegex,
                useCookies: s?.cookieJarEnabled ?? true
            ))
        } else {
            let attempts = 1 + min(max(0, retry), 5)
            var lastError: Error?
            var fetched: LegadoResponse?
            for i in 0..<attempts {
                if LegadoCancelToken.current?.isCancelled == true { throw CancellationError() }
                do {
                    if !skipRateLimit, let s { try LegadoRateLimit.acquire(s.bookSourceUrl, declaredRate: s.concurrentRate) }
                    var r = try LegadoHTTP.fetch(request, charset: charset, allowHTTPError: allowHTTPError, followRedirects: followRedirects, useCookies: s?.cookieJarEnabled ?? true)
                    if let type, !type.isEmpty { r.text = r.body.map { String(format: "%02x", $0) }.joined() }
                    fetched = r
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                    if i + 1 < attempts {
                        let waitEnd = Date().addingTimeInterval(min(Double(i + 1), 3.0))
                        while Date() < waitEnd {
                            if LegadoCancelToken.current?.isCancelled == true { throw CancellationError() }
                            Thread.sleep(forTimeInterval: min(0.1, max(0.01, waitEnd.timeIntervalSinceNow)))
                        }
                    }
                }
            }
            guard let ok = fetched else { throw lastError ?? LegadoError.network("请求失败") }
            resp = ok
        }
        return resp
    }
}

enum LegadoURL {
    /// `searchUrl` / `tocUrl` / … → request. Handles `{{key}}`, `{{page}}`, `{{js}}`, `<a,b,c>` page lists,
    /// `@js:` URLs and the `,{"method":…,"body":…,"charset":…,"headers":…}` option suffix.
    static func request(_ rule0: String, ctx: LegadoContext, base: String, analyzer: LegadoAnalyzer? = nil) throws -> LegadoRequest {
        var rule = rule0.trimmingCharacters(in: .whitespacesAndNewlines)
        let segs = LegadoAnalyzer.jsSegments(rule)
        if segs.contains(where: { if case .js = $0 { true } else { false } }) {
            var cur: Any = ""
            for s in segs {
                switch s {
                case .rule(let r): cur = r
                case .js(let code): cur = try ctx.evalJS(code, result: LegadoAnalyzer.textOf(cur), baseURL: base) ?? ""
                }
            }
            rule = LegadoAnalyzer.textOf(cur)
        }
        // <1,2,3> page lists
        // Legado keeps empty entries: `/type/1<,_{{page}}>.html` is `/type/1.html` on page 1 and `/type/1_2.html` after.
        if let page = ctx.page, let re = try? NSRegularExpression(pattern: "<([^<>]*,[^<>]*)>") {
            for m in re.matches(in: rule, range: NSRange(rule.startIndex..., in: rule)).reversed() {
                guard let whole = Range(m.range, in: rule), let inner = Range(m.range(at: 1), in: rule) else { continue }
                let items = rule[inner].split(separator: ",", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
                rule.replaceSubrange(whole, with: items[min(max(0, page - 1), items.count - 1)])
            }
        }
        // options suffix
        var options: [String: Any] = [:]
        if let r = Self.optionsStart(rule) {
            let tail = String(rule[rule.index(after: r.lowerBound)...])
            if let o = lenientObject(tail, ctx: ctx) {
                options = o
                rule = String(rule[..<r.lowerBound])
            }
        }
        let charset = options["charset"] as? String
        // {{ }} templates
        rule = try substitute(rule, ctx: ctx, base: base, charset: charset, encodeKey: true)
        // A template (e.g. {{qmTag(...)}}) may return a complete request + options.
        // Parse that suffix after evaluation, before URL encoding eats the JSON.
        if let range = Self.optionsStart(rule) {
            let tail = String(rule[rule.index(after: range.lowerBound)...])
            if let generated = lenientObject(tail, ctx: ctx) {
                options.merge(generated) { _, new in new }
                rule = String(rule[..<range.lowerBound])
            }
        }
        // `UrlOption.js`: transform URL before requesting
        if let jsOpt = options["js"] as? String, !jsOpt.isEmpty {
            let code = jsOpt.hasPrefix("@js:") ? String(jsOpt.dropFirst(4)) : jsOpt.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "")
            let transformed = LegadoAnalyzer.textOf(try ctx.evalJS(code, result: rule, baseURL: base)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !transformed.isEmpty { rule = transformed }
        }
        let effectiveOrigin = (options["origin"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? base
        guard let url = resolve(rule, base: effectiveOrigin) else { throw LegadoError.rule("网址无效：\(rule)") }
        var req = URLRequest(url: url, timeoutInterval: LegadoHTTP.currentDefaultTimeout)
        if let timeoutRaw = options["timeout"] {
            let ms = (timeoutRaw as? Double) ?? Double("\(timeoutRaw)") ?? 0
            if ms > 0 { req.timeoutInterval = min(max(ms / 1000.0, 1), 120) }
        }
        req.setValue(LegadoHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in try headers(ctx: ctx) { req.setValue(v, forHTTPHeaderField: k) }
        if let h = options["headers"] as? [String: Any] { for (k, v) in h { req.setValue("\(v)", forHTTPHeaderField: k) } }
        else if let hs = options["headers"] as? String, let d = hs.data(using: .utf8), let h = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
            for (k, v) in h { req.setValue("\(v)", forHTTPHeaderField: k) }
        }
        let method = (options["method"] as? String)?.uppercased() ?? "GET"
        if method == "POST" {
            req.httpMethod = "POST"
            var body: String
            if let b = options["body"] as? String { body = b }
            else if let b = options["body"], JSONSerialization.isValidJSONObject(b), let d = try? JSONSerialization.data(withJSONObject: b) { body = String(decoding: d, as: UTF8.self) }
            else { body = "" }
            body = try substitute(body, ctx: ctx, base: base, charset: charset, encodeKey: !body.hasPrefix("{"))
            if let bjs = options["bodyJs"] as? String, !bjs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let code = bjs.hasPrefix("@js:") ? String(bjs.dropFirst(4)) : bjs.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "")
                body = LegadoAnalyzer.textOf(try ctx.evalJS(code, result: body, baseURL: url.absoluteString))
            }
            let isJSON = body.trimmingCharacters(in: .whitespaces).hasPrefix("{") || body.trimmingCharacters(in: .whitespaces).hasPrefix("[")
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                req.setValue(isJSON ? "application/json; charset=UTF-8" : "application/x-www-form-urlencoded; charset=\(charset ?? "UTF-8")", forHTTPHeaderField: "Content-Type")
            }
            req.httpBody = isJSON ? Data(body.utf8) : (body.data(using: LegadoHTTP.encoding(charset) ?? .utf8) ?? Data(body.utf8))
        } else if method == "HEAD" {
            req.httpMethod = "HEAD"
        }
        let retry = (options["retry"] as? Int) ?? (options["retry"] as? String).flatMap(Int.init) ?? 0
        let followRedirects: Bool = {
            guard let fr = options["followRedirects"] else { return true }
            if let b = fr as? Bool { return b }
            return !["false", "0", "no"].contains("\(fr)".lowercased())
        }()
        let delayMs = (options["webViewDelayTime"] as? Int) ?? (options["webViewDelayTime"] as? String).flatMap(Int.init) ?? 0
        return LegadoRequest(
            request: req,
            charset: charset,
            type: options["type"] as? String,
            retry: retry,
            followRedirects: followRedirects,
            webView: LegadoBackstage.useWebView(options["webView"]),
            webJs: options["webJs"] as? String,
            webViewDelayMs: min(max(0, delayMs), 30_000),
            overrideUrlRegex: options["overrideUrlRegex"] as? String,
            ctx: ctx
        )
    }

    /// Options objects are often not strict JSON (single quotes, unquoted keys, line breaks): Legado reads them
    /// leniently, so fall back to evaluating them as a JS object literal.
    static func lenientObject(_ text: String, ctx: LegadoContext) -> [String: Any]? {
        if let d = text.data(using: .utf8), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { return o }
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") else { return nil }
        if let o = (try? ctx.js.eval("JSON.parse(JSON.stringify(" + text + "))", [:])) as? [String: Any] { return o }
        // Real sources write typographic quotes, e.g. `{webView:“true”}` (Gson reads them leniently).
        let normalized = text.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
        guard normalized != text else { return nil }
        return (try? ctx.js.eval("JSON.parse(JSON.stringify(" + normalized + "))", [:])) as? [String: Any]
    }

    /// The `}}` that closes a `{{` (JS inside may itself contain `}}`, e.g. `})()}}`): the first one that leaves the
    /// braces balanced.
    static func closing(_ s: Substring, after start: String.Index) -> Range<String.Index>? {
        var depth = 0
        var i = start
        var quote: Character?
        while i < s.endIndex {
            let c = s[i]
            if let q = quote { if c == "\\" { i = s.index(after: i) } else if c == q { quote = nil } }
            else if c == "'" || c == "\"" || c == "`" { quote = c }
            else if c == "{" { depth += 1 }
            else if c == "}" {
                if depth == 0, s[i...].hasPrefix("}}") { return i..<s.index(i, offsetBy: 2) }
                depth -= 1
            }
            if i < s.endIndex { i = s.index(after: i) }
        }
        return nil
    }

    /// The `,{` that starts the options object: the last one outside `{{ … }}` (JS inside may contain `,{`).
    static func optionsStart(_ rule: String) -> Range<String.Index>? {
        var outside: [Range<String.Index>] = []
        var i = rule.startIndex, depth = 0
        while i < rule.endIndex {
            if rule[i...].hasPrefix("{{") { depth += 1; i = rule.index(i, offsetBy: 2); continue }
            if depth > 0, rule[i...].hasPrefix("}}") { depth -= 1; i = rule.index(i, offsetBy: 2); continue }
            if depth == 0, rule[i] == "," {
                var next = rule.index(after: i)
                while next < rule.endIndex, rule[next].isWhitespace { next = rule.index(after: next) }
                if next < rule.endIndex, rule[next] == "{" { outside.append(i..<rule.index(after: next)) }
            }
            i = rule.index(after: i)
        }
        return outside.last
    }

    /// Replaces `{{key}}`, `{{page}}` and `{{js expression}}`; the keyword is percent-encoded in `charset`.
    static func substitute(_ s: String, ctx: LegadoContext, base: String, charset: String?, encodeKey: Bool) throws -> String {
        var out = "", rest = Substring(s)
        while let open = rest.range(of: "{{"), let close = closing(rest, after: open.upperBound) {
            out += rest[..<open.lowerBound]
            let inner = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            if inner == "key" { out += encodeKey ? LegadoHTTP.percentEncode(ctx.key ?? "", charset: charset) : (ctx.key ?? "") }
            else if inner == "page" { out += String(ctx.page ?? 1) }
            else { out += LegadoAnalyzer.textOf(try ctx.evalJS(inner, result: nil, baseURL: base)) }
            rest = rest[close.upperBound...]
        }
        out += rest
        // Legacy `searchKey` / `searchPage` placeholders.
        return out.replacingOccurrences(of: "searchKey", with: LegadoHTTP.percentEncode(ctx.key ?? "", charset: charset))
            .replacingOccurrences(of: "searchPage", with: String(ctx.page ?? 1))
    }

    static func resolve(_ s: String, base: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: t), u.scheme != nil { return u }
        let b = URL(string: base) ?? URL(string: base.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "")
        if let u = URL(string: t, relativeTo: b)?.absoluteURL { return u }
        return URL(string: t.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? t, relativeTo: b)?.absoluteURL
    }

    /// Absolute URL text for links found in pages (href / src values).
    static func absolute(_ s: String, base: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return "" }
        if t.contains(",{") { return t }   // keeps request options
        return resolve(t, base: base)?.absoluteString ?? t
    }

    static func headers(ctx: LegadoContext) throws -> [String: String] {
        guard var h = ctx.source.header?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty else {
            return LegadoSourceState.loginHeader(ctx.source.bookSourceUrl)
        }
        if h.hasPrefix("@js:") || h.hasPrefix("<js>") {
            let code = h.hasPrefix("@js:") ? String(h.dropFirst(4)) : h.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "")
            h = LegadoAnalyzer.textOf(try ctx.evalJS(code, result: nil, baseURL: ctx.source.bookSourceUrl))
        }
        var out = (h.data(using: .utf8).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]).mapValues { "\($0)" }
        // Login header (putLoginHeader) applies to every request of the source, like Legado.
        for (k, v) in LegadoSourceState.loginHeader(ctx.source.bookSourceUrl) { out[k] = v }
        return out
    }
}


/// Java byte[] ⇄ Data, and the crypto / zip primitives behind the Rhino compatibility layer.
enum LegadoBytes {
    static func json(_ d: Data) -> [Int] { d.map { Int(Int8(bitPattern: $0)) } }

    static func data(_ v: Any?) -> Data {
        guard let a = v as? [Any] else { return (v as? String).map { Data($0.utf8) } ?? Data() }
        return Data(a.map { v -> UInt8 in
                if let i = v as? Int { return UInt8(truncatingIfNeeded: i) }
                guard let d = v as? Double, d.isFinite, abs(d) < 1e15 else { return 0 }
                return UInt8(truncatingIfNeeded: Int(d))
        })
    }

    /// "AES/CBC/PKCS5Padding", "AES/GCM/NoPadding", "AES/ECB/NoPadding", "DES/…", "DESede/…".
    static func cipher(_ transformation: String, encrypt: Bool, key: Data, iv: Data?, data: Data) throws -> Data {
        let parts = transformation.uppercased().split(separator: "/").map(String.init)
        let alg = parts.first ?? "AES"
        let mode = parts.count > 1 ? parts[1] : "ECB"
        let padding = parts.count > 2 ? parts[2] : "PKCS5PADDING"
        if alg == "AES", mode == "GCM" {
            let symKey = SymmetricKey(data: key)
            let nonceData = iv ?? Data(count: 12)
            let nonce = try AES.GCM.Nonce(data: nonceData)
            if encrypt {
                let sealed = try AES.GCM.seal(data, using: symKey, nonce: nonce)
                return sealed.ciphertext + sealed.tag
            } else {
                guard data.count >= 16 else { throw LegadoError.rule("GCM 密文长度不足") }
                let ct = data.prefix(data.count - 16)
                let tag = data.suffix(16)
                let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
                return try AES.GCM.open(box, using: symKey)
            }
        }
        let (algorithm, block): (CCAlgorithm, Int) = alg.hasPrefix("DESEDE") || alg == "3DES" ? (CCAlgorithm(kCCAlgorithm3DES), kCCBlockSize3DES)
        : alg.hasPrefix("DES") ? (CCAlgorithm(kCCAlgorithmDES), kCCBlockSizeDES) : (CCAlgorithm(kCCAlgorithmAES), kCCBlockSizeAES128)
        var options = CCOptions(0)
        if padding != "NOPADDING" { options |= CCOptions(kCCOptionPKCS7Padding) }
        if mode == "ECB" { options |= CCOptions(kCCOptionECBMode) }
        var out = Data(count: data.count + block)
        var moved = 0
        let ivData = mode == "ECB" ? nil : iv
        let status = out.withUnsafeMutableBytes { o in data.withUnsafeBytes { i in key.withUnsafeBytes { k in (ivData ?? Data()).withUnsafeBytes { v in
                        CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), algorithm, options, k.baseAddress, key.count,
                            ivData == nil ? nil : v.baseAddress, i.baseAddress, data.count, o.baseAddress, o.count, &moved)
                    } } } }
        guard status == kCCSuccess else { throw LegadoError.rule("解密失败（\(transformation)）") }
        return out.prefix(moved)
    }

    static func hmac(alg: String, key: Data, data: Data) -> Data {
        let norm = alg.uppercased().replacingOccurrences(of: "-", with: "")
        let ccAlg: CCHmacAlgorithm
        let len: Int
        switch norm {
        case "HMACMD5", "MD5": ccAlg = CCHmacAlgorithm(kCCHmacAlgMD5); len = Int(CC_MD5_DIGEST_LENGTH)
        case "HMACSHA1", "SHA1": ccAlg = CCHmacAlgorithm(kCCHmacAlgSHA1); len = Int(CC_SHA1_DIGEST_LENGTH)
        case "HMACSHA512", "SHA512": ccAlg = CCHmacAlgorithm(kCCHmacAlgSHA512); len = Int(CC_SHA512_DIGEST_LENGTH)
        default: ccAlg = CCHmacAlgorithm(kCCHmacAlgSHA256); len = Int(CC_SHA256_DIGEST_LENGTH)
        }
        var out = Data(count: len)
        out.withUnsafeMutableBytes { o in
            key.withUnsafeBytes { k in
                data.withUnsafeBytes { d in
                    CCHmac(ccAlg, k.baseAddress, key.count, d.baseAddress, data.count, o.baseAddress)
                }
            }
        }
        return out
    }

    private static func secSignAlg(_ alg: String) -> SecKeyAlgorithm {
        let u = alg.uppercased()
        if u.contains("SHA512") { return .rsaSignatureMessagePKCS1v15SHA512 }
        if u.contains("SHA1") { return .rsaSignatureMessagePKCS1v15SHA1 }
        return .rsaSignatureMessagePKCS1v15SHA256
    }

    static func rsaSign(alg: String, key: Data, data: Data) throws -> Data {
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var err: Unmanaged<CFError>?
        guard let k = SecKeyCreateWithData(key as CFData, attrs as CFDictionary, &err),
              let sig = SecKeyCreateSignature(k, secSignAlg(alg), data as CFData, &err) as Data? else {
            throw LegadoError.rule("RSA 签名失败")
        }
        return sig
    }

    static func rsaVerify(alg: String, key: Data, data: Data, signature: Data) throws -> Bool {
        let k = try publicKey(key)
        var err: Unmanaged<CFError>?
        return SecKeyVerifySignature(k, secSignAlg(alg), data as CFData, signature as CFData, &err)
    }

    // MARK: RSA (hutool-style AsymmetricCrypto)

    /// X.509 SubjectPublicKeyInfo → PKCS#1 RSAPublicKey (what SecKeyCreateWithData wants).
    static func pkcs1(fromSPKI d: Data) -> Data {
        let b = [UInt8](d)
        // SPKI starts with SEQUENCE { SEQUENCE { OID rsaEncryption, NULL }, BIT STRING { RSAPublicKey } }.
        guard b.count > 24, b[0] == 0x30 else { return d }
        func len(_ i: inout Int) -> Int {
            let first = Int(b[i]); i += 1
            if first < 0x80 { return first }
            var n = 0
            for _ in 0..<(first & 0x7f) { n = (n << 8) | Int(b[i]); i += 1 }
            return n
        }
        var i = 1
        _ = len(&i) // outer SEQUENCE
        guard i < b.count, b[i] == 0x30 else { return d }
        i += 1; let algLen = len(&i); i += algLen       // AlgorithmIdentifier
        guard i < b.count, b[i] == 0x03 else { return d }
        i += 1; _ = len(&i); i += 1       // BIT STRING (+ unused-bits byte)
        return i < b.count ? Data(b[i...]) : d
    }

    static func publicKey(_ der: Data) throws -> SecKey {
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        var err: Unmanaged<CFError>?
        if let k = SecKeyCreateWithData(pkcs1(fromSPKI: der) as CFData, attrs as CFDictionary, &err) { return k }
        throw LegadoError.rule("RSA 公钥无效")
    }

    /// Public-key "decryption" (data was produced with the private key): raw RSA per block, then strip
    /// PKCS#1 v1.5 type-1/2 padding. Blocks are the modulus size.
    static func rsaPublicDecrypt(key: Data, data: Data) throws -> Data {
        let k = try publicKey(key)
        let block = SecKeyGetBlockSize(k)
        guard block > 11 else { throw LegadoError.rule("RSA 公钥无效") }
        var out = Data()
        var off = 0
        while off < data.count {
            let chunk = data.subdata(in: off..<min(data.count, off + block))
            off += block
            var err: Unmanaged<CFError>?
            guard let raw = SecKeyCreateEncryptedData(k, .rsaEncryptionRaw, chunk as CFData, &err) as Data? else { throw LegadoError.rule("RSA 解密失败") }
            let r = [UInt8](raw)
            // PKCS#1 v1.5: 00 01 FF..FF 00 data (or 00 02 random 00 data). Otherwise NoPadding (Android's default for
            // Cipher "RSA", which Legado's createAsymmetricCrypto uses): the plaintext is left-padded with zeros.
            if r.count > 2, r[0] == 0, r[1] == 1 || r[1] == 2, let sep = r[2...].firstIndex(of: 0), sep >= 10 {
                out.append(contentsOf: r[(sep + 1)...])
            } else {
                out.append(contentsOf: r.drop { $0 == 0 })
            }
        }
        return out
    }

    static func rsaPublicEncrypt(key: Data, data: Data) throws -> Data {
        let k = try publicKey(key)
        let block = SecKeyGetBlockSize(k) - 11
        var out = Data()
        var off = 0
        while off < data.count {
            var err: Unmanaged<CFError>?
            let chunk = data.subdata(in: off..<min(data.count, off + block))
            off += block
            guard let e = SecKeyCreateEncryptedData(k, .rsaEncryptionPKCS1, chunk as CFData, &err) as Data? else { throw LegadoError.rule("RSA 加密失败") }
            out.append(e)
        }
        return out
    }

    static func rsaPrivateDecrypt(key: Data, data: Data) throws -> Data {
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var err: Unmanaged<CFError>?
        guard let k = SecKeyCreateWithData(key as CFData, attrs as CFDictionary, &err) else { throw LegadoError.rule("RSA 私钥无效（需要 PKCS#1 格式）") }
        let block = SecKeyGetBlockSize(k)
        var out = Data()
        var off = 0
        while off < data.count {
            let chunk = data.subdata(in: off..<min(data.count, off + block))
            off += block
            guard let d = SecKeyCreateDecryptedData(k, .rsaEncryptionPKCS1, chunk as CFData, &err) as Data? else { throw LegadoError.rule("RSA 解密失败") }
            out.append(d)
        }
        return out
    }

    static func gzip(_ data: Data, encode: Bool) throws -> Data {
        guard data.count <= 16 * 1024 * 1024 else { throw LegadoError.rule("压缩输入过大") }
        var stream = z_stream()
        let status = encode
            ? deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            : inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw LegadoError.rule("GZIP 初始化失败") }
        defer { if encode { deflateEnd(&stream) } else { inflateEnd(&stream) } }
        var input = [UInt8](data), output = Data(), buffer = [UInt8](repeating: 0, count: 16384)
        try input.withUnsafeMutableBufferPointer { src in
            stream.next_in = src.baseAddress; stream.avail_in = uInt(src.count)
            while true {
                let result = buffer.withUnsafeMutableBufferPointer { dst -> Int32 in
                    stream.next_out = dst.baseAddress; stream.avail_out = uInt(dst.count)
                    return encode ? deflate(&stream, Z_FINISH) : zlib.inflate(&stream, Z_NO_FLUSH)
                }
                let count = buffer.count - Int(stream.avail_out)
                guard output.count + count <= 16 * 1024 * 1024 else { throw LegadoError.rule("GZIP 输出过大") }
                output.append(contentsOf: buffer.prefix(count))
                if result == Z_STREAM_END { break }
                guard result == Z_OK, count > 0 || stream.avail_in > 0 else { throw LegadoError.rule("GZIP 数据无效或截断") }
            }
        }
        return output
    }

    /// Raw deflate (Inflater(true)) or zlib-wrapped (header + adler32 trailer).
    static func inflate(_ d: Data, raw: Bool) throws -> Data {
        guard !d.isEmpty else { return Data() }
        var src = d
        if !raw, src.count > 6 { src = src.subdata(in: 2..<(src.count - 4)) }
        guard !src.isEmpty else { return Data() }
        var out = Data()
        let capacity = 64 * 1024
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { dst.deallocate() }
        var stream = compression_stream(dst_ptr: dst, dst_size: capacity, src_ptr: dst, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw LegadoError.rule("解压失败") }
        defer { compression_stream_destroy(&stream) }
        try src.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            guard let base = b.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = base
            stream.src_size = src.count
            while true {
                stream.dst_ptr = dst
                stream.dst_size = capacity
                let st = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                guard out.count + capacity - stream.dst_size <= 16 * 1024 * 1024 else { throw LegadoError.rule("解压内容过大") }
                out.append(dst, count: capacity - stream.dst_size)
                if st == COMPRESSION_STATUS_END { break }
                guard st == COMPRESSION_STATUS_OK else { throw LegadoError.rule("解压失败") }
            }
        }
        return out
    }
}
