import Foundation
import UIKit
import CoreGraphics
import ImageIO

/// Host-side content rule applied to every plugin / 采集站 result (plugins cannot opt out):
/// anything tagged or titled as involving minors is dropped.
/// The words themselves live in `ContentFilterStore` (seeded with defaults, editable in 我的 → 内容过滤词表).
enum ContentFilter {
    static var rules: ContentFilterRules { ContentFilterStore.shared.rules }
    static var cjk: [String] { rules.cjk }
    static var latin: [String] { rules.latin }

    static func isBlocked(_ texts: [String]) -> Bool { rules.blocks(texts) }
}

/// Plugin-provided images go through `idjimg://` refs so that every fetch is checked against that plugin's
/// media allow-list, uses only that plugin's cookies, and applies declared transforms natively.
enum PluginMedia {
    static let scheme = "idjimg://"
    static let allowedHeaders: Set<String> = ["referer", "user-agent", "origin", "accept", "accept-language"]

    static func ref(plugin: String, url: String, headers: [String: String]? = nil, transform: [String: Any]? = nil) -> String {
        guard !url.isEmpty else { return "" }
        var o: [String: Any] = ["u": url]
        if let h = headers?.filter({ allowedHeaders.contains($0.key.lowercased()) }), !h.isEmpty { o["h"] = h }
        if let transform, !transform.isEmpty { o["t"] = transform }
        let d = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
        let b64 = d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return scheme + plugin + "/" + b64
    }

    static func parse(_ ref: String) -> (plugin: String, url: URL, headers: [String: String], transform: [String: Any]?)? {
        guard ref.hasPrefix(scheme) else { return nil }
        let rest = ref.dropFirst(scheme.count)
        guard let slash = rest.lastIndex(of: "/") else { return nil }
        let plugin = String(rest[..<slash])
        var b64 = String(rest[rest.index(after: slash)...]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let d = Data(base64Encoded: b64), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let u = o["u"] as? String, let url = URL(string: u) else { return nil }
        return (plugin, url, o["h"] as? [String: String] ?? [:], o["t"] as? [String: Any])
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        let policy: DomainPolicy
        var blocked: String?
        init(policy: DomainPolicy) { self.policy = policy }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let u = request.url, let h = u.host, u.scheme == "https" || u.scheme == "http", policy.allows(h),
                  !NetGuard.isIPLiteral(h), !NetGuard.resolvesToBlocked(h) else { blocked = request.url?.host; return nil }
            return request
        }
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    static let directSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.timeoutIntervalForRequest = 20
        c.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "HTTPProxy": "", "HTTPSProxy": "", "SOCKSProxy": "",
        ]
        return URLSession(configuration: c)
    }()

    /// Display-ready payload returned by `loadForDisplay`: stripe-unscrambled images return `UIImage` directly
    /// so `CoverStore` never pays for a redundant JPEG re-encode + second JPEG decode on the hot display path.
    enum DisplayPayload: @unchecked Sendable {
        case data(Data)
        case image(UIImage)
    }

    /// Bounds concurrent CPU-heavy image transforms (stripe unscramble / AES / XOR) without blocking Swift concurrency threads.
    private actor TransformGate {
        private let limit: Int
        private var active = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(limit: Int) { self.limit = max(1, limit) }

        func acquire() async {
            if active < limit {
                active += 1
                return
            }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                waiters.append(cont)
            }
        }

        func release() {
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.resume()
            } else {
                active = max(0, active - 1)
            }
        }
    }

    private static let transformGate = TransformGate(limit: max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)))

    private static func withTransformSlot<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        await transformGate.acquire()
        do {
            try Task.checkCancellation()
            let res = try await Task.detached(priority: .userInitiated) {
                try autoreleasepool { try work() }
            }.value
            await transformGate.release()
            return res
        } catch {
            await transformGate.release()
            throw error
        }
    }

    /// Raw fetched bytes + parsed URL/transform (before image transform / decryption).
    private static func loadRaw(_ ref: String) async throws -> (data: Data, url: URL, transform: [String: Any]?) {
        guard let r = parse(ref) else { throw ProviderError.invalid("图片地址无效") }
        guard var rec = PluginStore.snapshot(r.plugin), rec.enabled else { throw ProviderError.invalid("插件未启用") }
        var policy = DomainPolicy(rec.manifest.mediaDomains + rec.manifest.httpDomains + rec.extraDomains)
        guard let host = r.url.host?.lowercased(), r.url.scheme == "https" || r.url.scheme == "http", !NetGuard.isIPLiteral(host) else {
            PluginLog.add(r.plugin, "✕ 图片域名未授权 \(r.url.host ?? "?")")
            throw ProviderError.invalid("图片域名未授权：\(r.url.host ?? "")")
        }
        if !policy.allows(host) {
            let granted = await PluginDomainAuthorizer.requestApprovalAsync(
                pluginID: r.plugin,
                pluginName: rec.manifest.name,
                host: host
            )
            if granted, let refreshed = PluginStore.snapshot(r.plugin) {
                rec = refreshed
                policy = DomainPolicy(rec.manifest.mediaDomains + rec.manifest.httpDomains + rec.extraDomains)
            }
        }
        guard policy.allows(host) else {
            PluginLog.add(r.plugin, "✕ 图片域名未授权 \(host)")
            throw ProviderError.invalid("图片域名未授权：\(host)")
        }
        let blocked = await Task.detached { NetGuard.resolvesToBlocked(host) }.value
        if blocked { throw ProviderError.invalid("图片地址解析到内网") }
        let data: Data
        if let fx = PluginFixtures.responder, let reply = fx(URLRequest(url: r.url)) { data = reply.body }
        else {
            var req = URLRequest(url: r.url)
            req.setValue(rec.learnedUA ?? PluginHostContext.defaultUA, forHTTPHeaderField: "User-Agent")
            let ck = CoverCrypto.kind(for: r.url.absoluteString)
            if ck == .legacyXOR {
                req.setValue(HuangguoClient.frontendURL + "/", forHTTPHeaderField: "Referer")
                req.setValue(HuangguoClient.frontendURL, forHTTPHeaderField: "Origin")
            }
            for (k, v) in r.headers where allowedHeaders.contains(k.lowercased()) { req.setValue(v, forHTTPHeaderField: k) }
            let cs = PluginRuntime.jar(r.plugin).cookies(for: r.url)
            for (k, v) in HTTPCookie.requestHeaderFields(with: cs) { req.setValue(v, forHTTPHeaderField: k) }
            var lastError: Error?
            var fetched: Data?
            let activeSession = rec.manifest.prefersDirect ? directSession : session
            for attempt in 0..<3 {
                let guardD = RedirectGuard(policy: policy)
                do {
                    let (d, resp) = try await activeSession.data(for: req, delegate: guardD)
                    if let b = guardD.blocked { throw ProviderError.invalid("图片跳转到未授权域名 \(b)") }
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200..<300).contains(code), !d.isEmpty else {
                        throw ProviderError.upstream("图片 HTTP \(code) · \(host)")
                    }
                    guard d.count <= 30 << 20 else { throw ProviderError.upstream("图片太大") }
                    let type = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                    let head = String(decoding: d.prefix(64), as: UTF8.self).lowercased()
                    let challenge = type.contains("text/html") || head.contains("<!doctype") || head.contains("<html")
                    if challenge {
                        if attempt < 2 { continue }
                        throw ProviderError.upstream("图片源返回验证页")
                    }
                    fetched = d
                    lastError = nil
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch let err as ProviderError {
                    if case .invalid = err { throw err }
                    lastError = err
                    guard attempt < 2 else { throw err }
                } catch {
                    lastError = error
                    guard attempt < 2 else { throw error }
                }
            }
            if let fetched {
                data = fetched
            } else {
                throw lastError ?? ProviderError.upstream("图片加载失败 · \(host)")
            }
        }
        return (data, r.url, r.transform)
    }

    /// Final image bytes (transform applied with bounded concurrency).
    static func load(_ ref: String) async throws -> Data {
        let raw = try await loadRaw(ref)
        if let t = raw.transform {
            nonisolated(unsafe) let transform = t
            return try await withTransformSlot {
                try apply(transform, raw.data)
            }
        }
        let ck = CoverCrypto.kind(for: raw.url.absoluteString)
        if ck != .plain {
            return try await withTransformSlot {
                try CoverCrypto.decrypt(raw.data, kind: ck)
            }
        }
        return raw.data
    }

    /// Display-optimized loader: stripe-unscrambled images return `UIImage` directly without JPEG re-encoding.
    static func loadForDisplay(_ ref: String) async throws -> DisplayPayload {
        let raw = try await loadRaw(ref)
        if let t = raw.transform {
            if (t["type"] as? String) == "stripes", let n = t["segments"] as? Int, n > 1 {
                let image = try await withTransformSlot { () throws -> UIImage in
                    guard let out = ImageStripes.unscrambleImage(raw.data, segments: n) else {
                        throw ProviderError.invalid("图片还原失败")
                    }
                    return out
                }
                return .image(image)
            }
            nonisolated(unsafe) let transform = t
            let bytes = try await withTransformSlot {
                try apply(transform, raw.data)
            }
            return .data(bytes)
        }
        let ck = CoverCrypto.kind(for: raw.url.absoluteString)
        if ck != .plain {
            let bytes = try await withTransformSlot {
                try CoverCrypto.decrypt(raw.data, kind: ck)
            }
            return .data(bytes)
        }
        return .data(raw.data)
    }

    static func apply(_ t: [String: Any], _ data: Data) throws -> Data {
        switch t["type"] as? String ?? "" {
        case "stripes":
            let n = t["segments"] as? Int ?? 0
            guard n > 1 else { return data }
            guard let img = UIImage(data: data)?.cgImage else { throw ProviderError.invalid("图片无法解码") }
            guard let out = ImageStripes.unscramble(img, segments: n) else { throw ProviderError.invalid("图片还原失败") }
            return UIImage(cgImage: out).jpegData(compressionQuality: 0.92) ?? data
        case "aes":
            let enc = t["keyEncoding"] as? String ?? "utf8"
            let key = try PluginCrypto.decode(t["key"] as? String ?? "", enc)
            let iv = try (t["iv"] as? String).map { try PluginCrypto.decode($0, enc) }
            var input = data
            if (t["encoding"] as? String) == "base64" { input = try PluginCrypto.decode(String(decoding: data, as: UTF8.self), "base64") }
            return try PluginCrypto.aes(encrypt: false, mode: t["mode"] as? String ?? "cbc", key: key, iv: iv, data: input,
                                        padding: (t["padding"] as? String ?? "pkcs7") != "none")
        case "xor":
            let enc = t["keyEncoding"] as? String ?? "utf8"
            let key = Array(try PluginCrypto.decode(t["key"] as? String ?? "", enc))
            guard !key.isEmpty else { return data }
            let cap = (t["maxBytes"] as? NSNumber)?.intValue ?? data.count
            var b = [UInt8](data)
            let n = min(max(0, cap), b.count)
            for i in 0..<n { b[i] ^= key[i % key.count] }
            let out = Data(b)
            if (t["dataUrl"] as? Bool) == true || out.starts(with: Data("data:image/".utf8)) {
                return try decodeDataURLImage(out)
            }
            return out
        default:
            return data
        }
    }

    private static func decodeDataURLImage(_ data: Data) throws -> Data {
        let head = String(decoding: data.prefix(64), as: UTF8.self)
        guard let marker = head.range(of: ";base64,", options: .caseInsensitive) else {
            throw ProviderError.invalid("图片 data URL 格式无效")
        }
        let offset = head.utf8.distance(from: head.startIndex, to: marker.upperBound)
        let b64 = String(decoding: data.dropFirst(offset), as: UTF8.self)
        guard let img = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !img.isEmpty else {
            throw ProviderError.invalid("图片 data URL Base64 无效")
        }
        return img
    }
}

/// 18comic-style horizontal stripe scramble (public JMComic algorithm, MIT reference implementation
/// hect0x7/JMComic-Crawler-Python `JmImageTool.decode_and_save`): the image is cut into `segments`
/// horizontal bands stored in reverse order; the first band of the original absorbs `height % segments` rows.
enum ImageStripes {
    /// (source y, destination y, height) for each band, in the original algorithm's coordinate system (top-left origin).
    static func plan(height h: Int, segments num: Int) -> [(src: Int, dst: Int, h: Int)] {
        guard num > 1, h >= num else { return [] }
        let over = h % num
        var out: [(Int, Int, Int)] = []
        for i in 0..<num {
            var move = h / num
            let ySrc = h - move * (i + 1) - over
            var yDst = move * i
            if i == 0 { move += over } else { yDst += over }
            out.append((ySrc, yDst, move))
        }
        return out
    }

    static func unscrambleImage(_ data: Data, segments: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        guard let out = unscramble(img, segments: segments) else { return nil }
        return UIImage(cgImage: out, scale: 1, orientation: .up)
    }

    static func unscramble(_ img: CGImage, segments: Int) -> CGImage? {
        let w = img.width, h = img.height
        let bands = plan(height: h, segments: segments)
        guard !bands.isEmpty else { return img }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for b in bands {
            guard let piece = img.cropping(to: CGRect(x: 0, y: b.src, width: w, height: b.h)) else { return nil }
            // CGContext origin is bottom-left.
            ctx.draw(piece, in: CGRect(x: 0, y: h - b.dst - b.h, width: w, height: b.h))
        }
        return ctx.makeImage()
    }

    /// Inverse (used by tests to build scrambled fixtures).
    static func scramble(_ img: CGImage, segments: Int) -> CGImage? {
        let w = img.width, h = img.height
        let bands = plan(height: h, segments: segments)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for b in bands {
            guard let piece = img.cropping(to: CGRect(x: 0, y: b.dst, width: w, height: b.h)) else { return nil }
            ctx.draw(piece, in: CGRect(x: 0, y: h - b.src - b.h, width: w, height: b.h))
        }
        return ctx.makeImage()
    }
}

/// Shared output validation for plugin results.
enum PluginOut {
    static func s(_ v: Any?, max: Int = 300) -> String {
        let t = (v as? String) ?? (v as? NSNumber)?.stringValue ?? ""
        return String(t.trimmingCharacters(in: .whitespacesAndNewlines).prefix(max))
    }
    static func url(_ v: Any?) -> String {
        let u = s(v, max: 2000)
        return u.hasPrefix("https://") || u.hasPrefix("http://") ? u : ""
    }
    /// Sources repeat entries; list views need ids that differ.
    static func unique<T, K: Hashable>(_ list: [T], _ key: (T) -> K) -> [T] {
        var seen = Set<K>()
        return list.filter { seen.insert(key($0)).inserted }
    }
    static func strings(_ v: Any?, max: Int = 30) -> [String] {
        unique(((v as? [Any]) ?? []).prefix(max).map { s($0, max: 60) }.filter { !$0.isEmpty }) { $0 }
    }
    static func headers(_ v: Any?) -> [String: String] {
        var out: [String: String] = [:]
        for (k, val) in (v as? [String: Any]) ?? [:] where PluginMedia.allowedHeaders.contains(k.lowercased()) {
            let value=s(val,max:500)
            if !value.unicodeScalars.contains(where:{$0.value<32 || $0.value==127}) {out[k]=value}
        }
        return out
    }
    static func transform(_ v: Any?) -> [String: Any]? {
        guard let t = v as? [String: Any], ["stripes", "aes", "xor"].contains(t["type"] as? String ?? "") else { return nil }
        return t
    }

    static func categories(_ v: Any?) -> [PluginCategory] {
        let all = ((v as? [[String: Any]]) ?? []).prefix(60).compactMap { c -> PluginCategory? in
            let id = s(c["id"]), name = s(c["name"], max: 40)
            guard !id.isEmpty, !name.isEmpty, !ContentFilter.isBlocked([name, id]) else { return nil }
            let group = s(c["group"], max: 30).nilIfEmpty
            let isHome: Bool? = (c["isHome"] as? Bool == true) ? true : nil
            return PluginCategory(id: id, name: name, isRank: c["isRank"] as? Bool ?? false, group: group, isHome: isHome)
        }
        return unique(all) { $0.id }
    }
}

// MARK: - Comic plugins

struct JSComicProvider: MangaProvider {
    let source: MangaSourceID
    var pluginID: String { source.pluginID ?? "" }
    static let homeID = "__home"

    var categories: [MangaCategory] {
        [MangaCategory(id: Self.homeID, title: "推荐")] + (PluginStore.snapshot(pluginID)?.cachedCategories ?? []).map { MangaCategory(id: $0.id, title: $0.name) }
    }
    var imageHeaders: [String: String] { [:] }

    private func item(_ o: [String: Any]) -> MangaItem? {
        let id = PluginOut.s(o["id"]), title = PluginOut.s(o["title"], max: 200)
        guard !id.isEmpty, !title.isEmpty else { return nil }
        let tags = PluginOut.strings(o["tags"]) + PluginOut.strings(o["badges"])
        guard !ContentFilter.isBlocked([title] + tags) else { return nil }
        let cover = PluginOut.url(o["cover"])
        return MangaItem(source: source, mangaId: id, title: title,
                         cover: PluginMedia.ref(plugin: pluginID, url: cover, headers: PluginOut.headers(o["coverHeaders"])),
                         author: PluginOut.s(o["author"], max: 80), tags: tags, latest: PluginOut.s(o["remarks"], max: 40))
    }

    private func page(_ v: Any) -> MangaPage {
        let o = v as? [String: Any] ?? [:]
        let items = PluginOut.unique(((o["items"] as? [[String: Any]]) ?? []).prefix(500).compactMap(item)) { $0.id }
        return MangaPage(items: items, hasMore: (o["hasMore"] as? Bool ?? false) && !items.isEmpty)
    }

    func list(_ c: MangaCategory, page p: Int) async throws -> MangaPage {
        if c.id == Self.homeID {
            if p > 1 { return MangaPage(items: [], hasMore: false) }
            let r = try await PluginRuntime.call(pluginID, "home", [:])
            let cats = PluginOut.categories((r as? [String: Any])?["categories"])
            let id = pluginID
            await MainActor.run { PluginStore.shared.cacheCategories(id, cats) }
            if let items = (r as? [String: Any])?["items"] as? [Any], !items.isEmpty { return page(r) }
            guard let first = cats.first else { return MangaPage(items: [], hasMore: false) }
            return page(try await PluginRuntime.call(pluginID, "category", ["id": first.id, "page": 1, "filters": [String: String]()]))
        }
        return page(try await PluginRuntime.call(pluginID, "category", ["id": c.id, "page": p, "filters": [String: String]()]))
    }

    func search(_ q: String, page p: Int) async throws -> MangaPage {
        page(try await PluginRuntime.call(pluginID, "search", ["keyword": q, "page": p]))
    }

    func detail(_ m: MangaItem) async throws -> MangaDetail {
        let o = try await PluginRuntime.call(pluginID, "detail", ["id": m.mangaId]) as? [String: Any] ?? [:]
        var item = m
        let title = PluginOut.s(o["title"], max: 200)
        if !title.isEmpty { item.title = title }
        let cover = PluginOut.url(o["cover"])
        if !cover.isEmpty { item.cover = PluginMedia.ref(plugin: pluginID, url: cover, headers: PluginOut.headers(o["coverHeaders"])) }
        let tags = PluginOut.strings(o["tags"])
        if !tags.isEmpty { item.tags = tags }
        let author = PluginOut.s(o["author"], max: 80)
        if !author.isEmpty { item.author = author }
        guard !ContentFilter.isBlocked([item.title] + item.tags) else { throw ProviderError.unsupported("该内容已被过滤") }
        let rawChapters: [(id: String, title: String)] = ((o["chapters"] as? [[String: Any]]) ?? []).prefix(5000).enumerated().compactMap { i, c in
            let id = PluginOut.s(c["id"]), name = PluginOut.s(c["name"], max: 120)
            return id.isEmpty ? nil : (id, name.isEmpty ? "第\(i + 1)话" : name)
        }
        let orderedChapters = Self.normalizeChapterOrder(rawChapters)
        let chapters = orderedChapters.enumerated().map {
            MangaChapter(chapterId: $0.element.id, title: $0.element.title, index: $0.offset)
        }
        let status = (o["status"] as? String) == "completed" ? "已完结" : (o["status"] as? String) == "ongoing" ? "连载中" : ""
        return MangaDetail(item: item, desc: PluginOut.s(o["desc"], max: 4000), status: status, chapters: chapters)
    }

    /// Many comic plugins return chapters newest-first (e.g. 120, 119, ..., 1).
    /// Normalize to chronological order (oldest-first) so "previous chapter" is always `index - 1`
    /// and "next chapter" is always `index + 1`.
    private static func normalizeChapterOrder(_ list: [(id: String, title: String)]) -> [(id: String, title: String)] {
        guard list.count >= 2 else { return list }
        let nums = list.compactMap { extractChapterNumber($0.title) }
        guard nums.count >= 2, let first = nums.first, let last = nums.last, first > last else { return list }
        var dec = 0, inc = 0
        for i in 1..<nums.count {
            if nums[i] < nums[i - 1] { dec += 1 }
            else if nums[i] > nums[i - 1] { inc += 1 }
        }
        return dec > inc ? Array(list.reversed()) : list
    }

    private static func extractChapterNumber(_ title: String) -> Double? {
        let patterns = [
            "第\\s*(\\d+(?:\\.\\d+)?)",
            "(?:ch(?:apter)?|ep(?:isode)?|vol)\\.?\\s*(\\d+(?:\\.\\d+)?)",
            "(\\d+(?:\\.\\d+)?)\\s*[话話章回卷集]",
            "^\\s*(\\d+(?:\\.\\d+)?)\\b",
        ]
        let ns = title as NSString
        let range = NSRange(location: 0, length: ns.length)
        for pat in patterns {
            if let rx = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let m = rx.firstMatch(in: title, range: range),
               m.numberOfRanges > 1 {
                let r = m.range(at: 1)
                if r.location != NSNotFound, let v = Double(ns.substring(with: r)) {
                    return v
                }
            }
        }
        return nil
    }

    func pages(_ m: MangaItem, _ c: MangaChapter) async throws -> [String] {
        let o = try await PluginRuntime.call(pluginID, "pages", ["id": m.mangaId, "mangaId": m.mangaId, "chapterId": c.chapterId]) as? [String: Any] ?? [:]
        let common = PluginOut.headers(o["headers"])
        let rawImages = (o["images"] as? [Any]) ?? []
        let imgs = rawImages.prefix(2000).compactMap { raw -> String? in
            if let s = raw as? String {
                let u = PluginOut.url(s)
                guard !u.isEmpty else { return nil }
                return PluginMedia.ref(plugin: pluginID, url: u, headers: common, transform: nil)
            }
            guard let i = raw as? [String: Any] else { return nil }
            let u = PluginOut.url(i["url"])
            guard !u.isEmpty else { return nil }
            let h = common.merging(PluginOut.headers(i["headers"])) { _, b in b }
            var t = i["transform"] as? [String: Any]
            if let tt = t, !["stripes", "aes"].contains(tt["type"] as? String ?? "") { t = nil }
            return PluginMedia.ref(plugin: pluginID, url: u, headers: h, transform: t)
        }
        guard !imgs.isEmpty else { throw ProviderError.upstream("插件没有返回图片") }
        return imgs
    }
}

// MARK: - Video plugins

struct JSVideoProvider: SiteProvider {
    let source: DramaSource
    var pluginID: String { source.pluginID ?? "" }
    static let homeID = "__home"
    private var isLivePlugin: Bool { PluginStore.snapshot(pluginID)?.manifest.type == .live }

    var categories: [SiteCategory] {
        let cached = PluginStore.snapshot(pluginID)?.cachedCategories ?? []
        let mapped = cached.map { SiteCategory(id: $0.id, title: $0.name, path: $0.id, isRank: $0.isRank, group: $0.group) }
        if cached.contains(where: { $0.isHome == true }) {
            return mapped
        }
        return [SiteCategory(id: Self.homeID, title: "推荐", path: Self.homeID)] + mapped
    }

    private func series(_ o: [String: Any]) -> HGSeries? {
        let id = PluginOut.s(o["id"]), title = PluginOut.s(o["title"], max: 200)
        guard !id.isEmpty, !title.isEmpty else { return nil }
        let tags = PluginOut.strings(o["tags"]) + PluginOut.strings(o["badges"])
        guard !ContentFilter.isBlocked([title] + tags) else { return nil }
        let cover = PluginMedia.ref(plugin: pluginID, url: PluginOut.url(o["cover"]), headers: PluginOut.headers(o["coverHeaders"]), transform: PluginOut.transform(o["coverTransform"]))
        let epCount = (o["episodeCount"] as? NSNumber)?.intValue ?? 0
        let playCount = (o["playCount"] as? NSNumber)?.intValue ?? 0
        let followCount = (o["followCount"] as? NSNumber)?.intValue ?? 0
        let rank = (o["rank"] as? NSNumber)?.intValue
        let isNew = (o["isNew"] as? Bool) ?? false
        let orient = (o["orientation"] as? String)
        return HGSeries(source: source, seriesId: id, title: title, cover: cover, rank: rank,
                        subtitle: PluginOut.s(o["remarks"], max: 40).nilIfEmpty,
                        author: PluginOut.s(o["author"], max: 80).nilIfEmpty,
                        actors: PluginOut.strings(o["actors"]),
                        episodeCount: epCount, playCount: playCount, followCount: followCount,
                        orientation: orient == "portrait" || orient == "landscape" ? orient : nil,
                        isNew: isNew, tags: tags)
    }

    private func page(_ v: Any, _ p: Int) -> HGPage {
        let o = v as? [String: Any] ?? [:]
        let items = PluginOut.unique(((o["items"] as? [[String: Any]]) ?? []).prefix(500).compactMap(series)) { $0.id }
        let nextOff = (o["nextOffset"] as? NSNumber)?.intValue ?? (p + 1)
        let nextCur = PluginOut.s(o["nextCursor"], max: 500).nilIfEmpty
        let sess = PluginOut.s(o["sessionId"], max: 500).nilIfEmpty
        return HGPage(items: items, hasMore: (o["hasMore"] as? Bool ?? false) && !items.isEmpty,
                      nextOffset: nextOff, nextCursor: nextCur, sessionId: sess)
    }

    func list(_ c: SiteCategory, page p: Int) async throws -> HGPage {
        if c.id == Self.homeID || c.id.isEmpty {
            if !PluginRuntime.supportsCapability(pluginID, "home"),
               PluginRuntime.supportsCapability(pluginID, "category") {
                let r = try await PluginRuntime.call(pluginID, "category", ["id": "", "page": p, "filters": [String: String]()])
                if p == 1 {
                    let cats = PluginOut.categories((r as? [String: Any])?["categories"])
                    if !cats.isEmpty {
                        let id = pluginID
                        await MainActor.run { PluginStore.shared.cacheCategories(id, cats) }
                    }
                }
                return page(r, p)
            }
            if p > 1 { return HGPage(items: [], hasMore: false) }
            let r = try await PluginRuntime.call(pluginID, "home", [:])
            let cats = PluginOut.categories((r as? [String: Any])?["categories"])
            let id = pluginID
            await MainActor.run { PluginStore.shared.cacheCategories(id, cats) }
            if let items = (r as? [String: Any])?["items"] as? [Any], !items.isEmpty { return page(r, 1) }
            guard let first = cats.first else { return HGPage(items: [], hasMore: false) }
            return page(try await PluginRuntime.call(pluginID, "category", ["id": first.id, "page": 1, "filters": [String: String]()]), 1)
        }
        return page(try await PluginRuntime.call(pluginID, "category", ["id": c.id, "page": p, "filters": [String: String]()]), p)
    }

    /// Board paging supporting both page-number plugins and offset/sessionId rank plugins (e.g. Hongguo).
    func listBoard(_ c: SiteCategory, prev: HGPage, seenIds: [String]) async throws -> HGPage {
        if c.id == Self.homeID || c.id.isEmpty {
            return try await list(c, page: seenIds.isEmpty ? 1 : 2)
        }
        let nextPage: Int
        if seenIds.isEmpty {
            nextPage = 1
        } else if prev.sessionId == nil, let reported = prev.nextOffset, reported >= 2 {
            nextPage = reported
        } else {
            nextPage = max(2, seenIds.count / 12 + 1)
        }
        var arg: [String: Any] = ["id": c.id, "page": nextPage, "filters": [String: String]()]
        if let off = prev.nextOffset, !seenIds.isEmpty { arg["offset"] = off }
        if let sess = prev.sessionId, !sess.isEmpty { arg["sessionId"] = sess }
        if !seenIds.isEmpty { arg["seenIds"] = Array(seenIds.prefix(200)) }
        return page(try await PluginRuntime.call(pluginID, "category", arg), nextPage)
    }

    /// Optional multi-dimensional filter panel (`filterPanel({ genre })`).
    func filterPanel(genre: String = "") async throws -> HGPanel {
        let o = try await PluginRuntime.call(pluginID, "filterPanel", ["genre": genre]) as? [String: Any] ?? [:]
        let rows: [HGFilterRow] = ((o["rows"] as? [[String: Any]]) ?? []).prefix(20).compactMap { r in
            let type = PluginOut.s(r["type"], max: 60)
            let name = PluginOut.s(r["name"], max: 40)
            let items: [HGFilterOption] = ((r["items"] as? [[String: Any]]) ?? []).prefix(100).compactMap { it in
                let id = PluginOut.s(it["id"], max: 80)
                let label = PluginOut.s(it["name"], max: 40)
                guard !id.isEmpty, !label.isEmpty, !ContentFilter.isBlocked([label]) else { return nil }
                return HGFilterOption(id: id, name: label)
            }
            guard !type.isEmpty, !items.isEmpty else { return nil }
            let stRaw = r["selectType"]
            let st: Int? = (stRaw as? NSNumber)?.intValue ?? ((stRaw as? String) == "single" ? 2 : ((stRaw as? String) == "multi" ? 1 : nil))
            return HGFilterRow(type: type, name: name.isEmpty ? type : name, selectType: st, items: items)
        }
        return HGPanel(rows: rows)
    }

    /// Optional multi-dimensional filtered query (`category({ id: "__filter", filters, offset, sessionId, seenIds })`).
    func filteredList(filterIds: [String], offset: Int = 0, sessionId: String? = nil, seenIds: [String] = []) async throws -> HGPage {
        var arg: [String: Any] = [
            "id": "__filter",
            "page": max(1, offset / 12 + 1),
            "filters": filterIds,
            "offset": offset,
            "seenIds": Array(seenIds.prefix(200)),
        ]
        if let sessionId, !sessionId.isEmpty { arg["sessionId"] = sessionId }
        return page(try await PluginRuntime.call(pluginID, "category", arg), max(1, offset / 12 + 1))
    }

    /// Optional search suggestions (`suggestions({ keyword, limit })`).
    func suggestions(_ keyword: String, limit: Int = 10) async throws -> [HGSeries] {
        let raw = try await PluginRuntime.call(pluginID, "suggestions", ["keyword": keyword, "limit": limit], timeout: 8, countWatchdog: false)
        let list: [[String: Any]]
        if let o = raw as? [String: Any], let arr = o["items"] as? [[String: Any]] {
            list = arr
        } else if let arr = raw as? [[String: Any]] {
            list = arr
        } else {
            return []
        }
        return PluginOut.unique(list.prefix(limit).compactMap(series)) { $0.id }
    }

    /// Optional people / actor ranking (`peopleRank({ offset, sessionId, startRank })`).
    func peopleRank(offset: Int = 0, sessionId: String = "", limit: Int = 20, startRank: Int = 0) async throws -> HGActorRankPage {
        let o = try await PluginRuntime.call(pluginID, "peopleRank", [
            "offset": offset, "sessionId": sessionId, "limit": limit, "startRank": startRank
        ], timeout: 15) as? [String: Any] ?? [:]
        var actors: [HGRankedActor] = []
        for (idx, raw) in ((o["items"] as? [[String: Any]]) ?? []).prefix(100).enumerated() {
            let id = PluginOut.s(raw["id"], max: 80)
            let name = PluginOut.s(raw["name"], max: 80)
            guard !id.isEmpty, !name.isEmpty, !ContentFilter.isBlocked([name]) else { continue }
            let avatar = PluginMedia.ref(plugin: pluginID, url: PluginOut.url(raw["avatar"]), headers: PluginOut.headers(raw["avatarHeaders"]))
            let rank = (raw["rank"] as? NSNumber)?.intValue ?? (startRank + idx + 1)
            let score = PluginOut.s(raw["score"] ?? raw["heat"], max: 80)
            let intro = PluginOut.s(raw["intro"], max: 500)
            let subTitles = PluginOut.strings(raw["subTitles"], max: 10)
            let changeInt = (raw["change"] as? NSNumber)?.intValue ?? 3
            let changeNum = (raw["changeNum"] as? NSNumber)?.intValue ?? 0
            let gStr = PluginOut.s(raw["gender"], max: 16).lowercased()
            let gender: HGRankedActor.Gender = gStr == "male" ? .male : (gStr == "female" ? .female : ActorGender.infer(name: name, intro: intro))
            actors.append(HGRankedActor(rank: rank, id: id, name: name, avatar: avatar, score: score, intro: intro,
                                        subTitles: subTitles, change: .init(rawValue: changeInt) ?? .flat,
                                        changeNum: changeNum, gender: gender))
        }
        let nextOff = (o["nextOffset"] as? NSNumber)?.intValue ?? (offset + actors.count)
        let sess = PluginOut.s(o["sessionId"], max: 500)
        return HGActorRankPage(
            actors: actors,
            rankDate: PluginOut.s(o["rankDate"], max: 40),
            hasMore: (o["hasMore"] as? Bool ?? false) && !actors.isEmpty,
            nextOffset: nextOff,
            sessionId: sess.isEmpty ? sessionId : sess
        )
    }

    /// Optional person / actor profile + filmography (`person({ id })`).
    func person(id: String) async throws -> (profile: HGActorProfile, works: HGActorWorks) {
        let o = try await PluginRuntime.call(pluginID, "person", ["id": id], timeout: 15) as? [String: Any] ?? [:]
        let p = (o["person"] as? [String: Any]) ?? o
        let pid = PluginOut.s(p["id"], max: 80).nonEmptyOr(id)
        let name = PluginOut.s(p["name"], max: 80)
        let avatar = PluginMedia.ref(plugin: pluginID, url: PluginOut.url(p["avatar"]), headers: PluginOut.headers(p["avatarHeaders"]))
        let actor = HGCelebrity(id: pid, name: name, avatar: avatar, role: PluginOut.s(p["role"], max: 80),
                                intro: PluginOut.s(p["intro"], max: 2000), pluginID: pluginID)
        let related: [HGCelebrity] = ((o["related"] as? [[String: Any]]) ?? []).prefix(40).compactMap { r in
            let rid = PluginOut.s(r["id"], max: 80)
            let rname = PluginOut.s(r["name"], max: 80)
            guard !rid.isEmpty, !rname.isEmpty else { return nil }
            return HGCelebrity(id: rid, name: rname,
                               avatar: PluginMedia.ref(plugin: pluginID, url: PluginOut.url(r["avatar"])),
                               role: PluginOut.s(r["role"], max: 80), intro: PluginOut.s(r["intro"], max: 500),
                               pluginID: pluginID)
        }
        let worksList = PluginOut.unique(((o["works"] as? [[String: Any]]) ?? []).prefix(300).compactMap(series)) { $0.id }
        let total = max((o["total"] as? NSNumber)?.intValue ?? 0, worksList.count)
        return (HGActorProfile(actor: actor, related: related), HGActorWorks(items: worksList, total: total))
    }

    func search(_ q: String, page p: Int) async throws -> HGPage {
        try await search(q, page: p, cursor: nil)
    }

    func search(_ q: String, page p: Int, cursor: String?) async throws -> HGPage {
        var arg: [String: Any] = ["keyword": q, "page": p]
        if let cursor, !cursor.isEmpty { arg["cursor"] = cursor }
        return page(try await PluginRuntime.call(pluginID, "search", arg), p)
    }

    /// Synthesizes a direct-playable live detail with one channel episode (`vid = s.seriesId`, `title = s.title`)
    /// when a `type: "live"` plugin does not implement `detail()` or `detail()` fails / returns empty lines.
    private func synthesizedLiveDetail(for s: HGSeries) -> HGSeriesDetail {
        let title = s.title.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOr(s.seriesId)
        let ep = HGEpisode(
            ep: 1,
            vid: s.seriesId,
            duration: 0,
            title: title,
            page: s.subtitle?.nilIfEmpty ?? source.label
        )
        var det = HGSeriesDetail(
            source: source,
            seriesId: s.seriesId,
            title: title,
            cover: s.cover,
            desc: "",
            author: s.author,
            actors: s.actors,
            onlineTime: s.onlineTime,
            totalEps: 1,
            episodes: [ep],
            tags: s.tags,
            episodeLabel: "直播"
        )
        det.isLive = true
        return det
    }

    func detail(_ s: HGSeries) async throws -> HGSeriesDetail {
        try await detail(s, page: 1, cursor: nil)
    }

    func detail(_ s: HGSeries, page p: Int, cursor: String? = nil) async throws -> HGSeriesDetail {
        let livePlugin = isLivePlugin
        if livePlugin && !PluginRuntime.supportsCapability(pluginID, "detail") {
            guard !ContentFilter.isBlocked([s.title] + s.tags) else { throw ProviderError.unsupported("该内容已被过滤") }
            return synthesizedLiveDetail(for: s)
        }
        var arg: [String: Any] = ["id": s.seriesId, "page": max(1, p)]
        if let cursor, !cursor.isEmpty { arg["cursor"] = cursor }
        let rawResult: Any
        do {
            rawResult = try await PluginRuntime.call(pluginID, "detail", arg)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if livePlugin {
                guard !ContentFilter.isBlocked([s.title] + s.tags) else { throw ProviderError.unsupported("该内容已被过滤") }
                return synthesizedLiveDetail(for: s)
            }
            throw error
        }
        let o = rawResult as? [String: Any] ?? [:]
        let isLive = livePlugin || (o["isLive"] as? Bool == true)
        let title = PluginOut.s(o["title"], max: 200).nonEmptyOr(s.title)
        let tags = PluginOut.strings(o["tags"])
        guard !ContentFilter.isBlocked([title] + tags) else { throw ProviderError.unsupported("该内容已被过滤") }
        let rawLines = ((o["lines"] as? [[String: Any]]) ?? []).prefix(20)
        var playLines: [HGPlayLine] = []
        for (li, line) in rawLines.enumerated() {
            let lineName = PluginOut.s(line["name"], max: 40).nonEmptyOr("线路 \(li + 1)")
            var lineEps: [HGEpisode] = []
            for (i, e) in ((line["episodes"] as? [[String: Any]]) ?? []).prefix(3000).enumerated() {
                let id = PluginOut.s(e["id"], max: 2000)
                guard !id.isEmpty else { continue }
                let fallbackName = isLive ? "频道 \(i + 1)" : "第\(i + 1)集"
                lineEps.append(HGEpisode(ep: lineEps.count + 1, vid: id, duration: (e["duration"] as? NSNumber)?.intValue ?? 0,
                                         title: PluginOut.s(e["name"], max: 80).nonEmptyOr(fallbackName), page: lineName))
            }
            if !lineEps.isEmpty { playLines.append(HGPlayLine(id: "l\(li)", name: lineName, episodes: lineEps)) }
        }
        var eps = playLines.first?.episodes ?? []
        let parsedBlocks = await parseDetailBlocks(o["blocks"])
        let isListMode = PluginOut.s(o["mode"], max: 20).lowercased() == "list"
        let parsedNested: [HGSeries] = isListMode
            ? PluginOut.unique(((o["items"] as? [[String: Any]]) ?? []).prefix(2000).compactMap(series)) { $0.id }
            : []
        if isLive && eps.isEmpty && parsedBlocks.isEmpty && parsedNested.isEmpty {
            eps = [HGEpisode(ep: 1, vid: s.seriesId, duration: 0, title: title, page: s.subtitle?.nilIfEmpty ?? source.label)]
        }
        let cover = PluginOut.url(o["cover"])
        let cast: [HGCelebrity] = ((o["cast"] as? [[String: Any]]) ?? []).prefix(40).compactMap { c in
            let cname = PluginOut.s(c["name"], max: 80)
            guard !cname.isEmpty else { return nil }
            return HGCelebrity(
                id: PluginOut.s(c["id"], max: 80),
                name: cname,
                avatar: PluginMedia.ref(plugin: pluginID, url: PluginOut.url(c["avatar"])),
                role: PluginOut.s(c["role"], max: 80),
                intro: PluginOut.s(c["intro"], max: 500),
                pluginID: pluginID
            )
        }
        let rawSeasons = PluginOut.unique(((o["seasons"] as? [[String: Any]]) ?? []).prefix(30).compactMap(series)) { $0.id }
        let seasons = rawSeasons.contains(where: { SeasonParser.parse($0.title).explicit })
            ? SeasonParser.sorted(rawSeasons)
            : rawSeasons
        let actorNames = !cast.isEmpty ? cast.map(\.name) : PluginOut.strings(o["actors"])
        let epLabel = PluginOut.s(o["episodeLabel"], max: 40)
        let totalEps = max((o["totalEps"] as? NSNumber)?.intValue ?? 0, eps.count)
        let defaultEpLabel: String = {
            if isLive { return eps.count > 1 ? "共\(eps.count)个频道" : "直播" }
            return eps.count > 1 ? "共\(eps.count)集" : "长视频"
        }()
        var det = HGSeriesDetail(
            source: source, seriesId: s.seriesId, title: title,
            cover: cover.isEmpty ? s.cover : PluginMedia.ref(plugin: pluginID, url: cover, headers: PluginOut.headers(o["coverHeaders"]), transform: PluginOut.transform(o["coverTransform"])),
            desc: PluginOut.s(o["desc"], max: 4000),
            author: PluginOut.s(o["director"] ?? o["author"], max: 80).nilIfEmpty,
            actors: actorNames,
            onlineTime: (o["onlineTime"] as? NSNumber)?.intValue ?? 0,
            totalEps: totalEps,
            episodes: eps,
            relatedSeries: seasons,
            cast: cast,
            tags: tags,
            favoriteCount: (o["favoriteCount"] as? NSNumber)?.intValue ?? 0,
            episodeLabel: epLabel.isEmpty ? defaultEpLabel : epLabel,
            releaseTime: (o["releaseTime"] as? NSNumber)?.intValue ?? 0,
            lines: playLines.count > 1 ? playLines : [],
            isLive: isLive
        )
        det.rating = (o["rating"] as? NSNumber)?.doubleValue ?? 0
        det.ratingCount = PluginOut.s(o["ratingCount"], max: 40)
        det.hotText = PluginOut.s(o["hotText"], max: 40)
        det.blocks = parsedBlocks
        if isListMode {
            det.nestedItems = parsedNested
            let rawTotal = (o["total"] as? NSNumber)?.intValue
                ?? (o["totalCount"] as? NSNumber)?.intValue
                ?? Int(PluginOut.s(o["total"] ?? o["totalCount"], max: 20))
                ?? 0
            det.nestedTotal = max(rawTotal, det.nestedItems.count)
            det.nestedHasMore = (o["hasMore"] as? Bool) ?? ((o["hasMore"] as? NSNumber)?.boolValue ?? false)
            let explicitNext = (o["nextPage"] as? NSNumber)?.intValue ?? (p + 1)
            det.nestedNextPage = max(p + 1, explicitNext)
            det.nestedNextCursor = PluginOut.s(o["nextCursor"] ?? o["cursor"], max: 500).nilIfEmpty
            if !det.nestedItems.isEmpty || det.nestedTotal > 0 {
                if det.cover.isEmpty, let firstCover = det.nestedItems.first(where: { !$0.cover.isEmpty })?.cover {
                    det.cover = firstCover
                }
                if epLabel.isEmpty {
                    det.episodeLabel = "共 \(max(det.nestedTotal, det.nestedItems.count)) 部作品"
                }
            }
        }
        return det
    }

    private func parseDetailBlocks(_ raw: Any?) async -> [HGDetailBlock] {
        guard let list = raw as? [[String: Any]], !list.isEmpty else { return [] }
        var rec = PluginStore.snapshot(pluginID)
        var policy = DomainPolicy((rec?.manifest.mediaDomains ?? []) + (rec?.manifest.httpDomains ?? []) + (rec?.extraDomains ?? []))
        func ensureHostAllowed(_ host: String) async -> Bool {
            if policy.allows(host) { return true }
            let granted = await PluginDomainAuthorizer.requestApprovalAsync(
                pluginID: pluginID,
                pluginName: rec?.manifest.name ?? pluginID,
                host: host
            )
            if granted, let refreshed = PluginStore.snapshot(pluginID) {
                rec = refreshed
                policy = DomainPolicy(refreshed.manifest.mediaDomains + refreshed.manifest.httpDomains + refreshed.extraDomains)
            }
            return policy.allows(host)
        }
        var out: [HGDetailBlock] = []
        for (idx, item) in list.prefix(80).enumerated() {
            let kind = PluginOut.s(item["type"], max: 20).lowercased()
            switch kind {
            case "text":
                let rawText = ((item["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let text = String(rawText.prefix(12000))
                guard !text.isEmpty, !ContentFilter.isBlocked([text]) else { continue }
                let heading = PluginOut.s(item["style"], max: 20).lowercased() == "heading"
                out.append(HGDetailBlock(id: "b\(idx)", kind: .text(text, heading: heading)))
            case "image":
                let u = PluginOut.url(item["url"])
                guard let url = URL(string: u), let host = url.host?.lowercased(), url.scheme == "https" || url.scheme == "http",
                      !NetGuard.isIPLiteral(host), await ensureHostAllowed(host) else { continue }
                let caption = PluginOut.s(item["caption"], max: 300).nilIfEmpty
                if let caption, ContentFilter.isBlocked([caption]) { continue }
                let ref = PluginMedia.ref(plugin: pluginID, url: u, headers: PluginOut.headers(item["headers"]), transform: PluginOut.transform(item["transform"]))
                out.append(HGDetailBlock(id: "b\(idx)", kind: .image(url: ref, caption: caption)))
            case "video", "audio":
                let isAudio = kind == "audio"
                let u = PluginOut.url(item["url"])
                guard let url = URL(string: u), let host = url.host?.lowercased(), url.scheme == "https",
                      url.user == nil, url.password == nil, (url.port == nil || url.port == 443),
                      !NetGuard.isIPLiteral(host), await ensureHostAllowed(host) else { continue }
                if PluginFixtures.responder == nil {
                    let blocked = await Task.detached { NetGuard.resolvesToBlocked(host) }.value
                    if blocked { continue }
                }
                let fmtRaw = PluginOut.s(item["format"], max: 16).lowercased()
                let fmt = fmtRaw.isEmpty ? (u.lowercased().contains(".m3u8") ? "hls" : (isAudio ? "mp3" : "mp4")) : fmtRaw
                let posterRaw = PluginOut.url(item["poster"])
                let poster: String? = {
                    guard !posterRaw.isEmpty, let pu = URL(string: posterRaw), let ph = pu.host,
                          policy.allows(ph), !NetGuard.isIPLiteral(ph) else { return nil }
                    let phdr = PluginOut.headers(item["posterHeaders"] ?? item["headers"])
                    let ptf = PluginOut.transform(item["posterTransform"] ?? item["transform"])
                    return PluginMedia.ref(plugin: pluginID, url: posterRaw, headers: phdr, transform: ptf)
                }()
                var hdrs = PluginOut.headers(item["headers"])
                if hdrs["User-Agent"] == nil { hdrs["User-Agent"] = rec?.learnedUA ?? PluginHostContext.defaultUA }
                let caption = PluginOut.s(item["caption"], max: 300).nilIfEmpty
                if let caption, ContentFilter.isBlocked([caption]) { continue }
                if isAudio {
                    out.append(HGDetailBlock(id: "b\(idx)", kind: .audio(url: u, format: fmt, poster: poster, headers: hdrs, caption: caption)))
                } else {
                    out.append(HGDetailBlock(id: "b\(idx)", kind: .video(url: u, format: fmt, poster: poster, headers: hdrs, caption: caption)))
                }
            default:
                continue
            }
        }
        return out
    }

    /// Session-authorized playback stream URL policy: HTTPS port 443 only, no credentials,
    /// allows public unicast IP literals (e.g. direct 4K CDN nodes with valid IP TLS certs)
    /// while strictly rejecting all loopback / RFC1918 / link-local / CGNAT / ULA / multicast IPs
    /// and domains resolving to blocked ranges.
    static func isAllowedPlaybackStreamURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let host = url.host, url.scheme == "https",
              url.user == nil, url.password == nil, (url.port == nil || url.port == 443) else {
            return false
        }
        if NetGuard.isIPLiteral(host) {
            let clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return !NetGuard.isBlockedIP(clean)
        }
        return !NetGuard.resolvesToBlocked(host)
    }

    static func validatedPublicPlaybackURL(_ raw: String) async -> URL? {
        guard let url = URL(string: raw), let host = url.host, url.scheme == "https",
              url.user == nil, url.password == nil, (url.port == nil || url.port == 443) else {
            return nil
        }
        let cleanHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let blocked: Bool
        if NetGuard.isIPLiteral(host) {
            blocked = NetGuard.isBlockedIP(cleanHost)
        } else {
            blocked = await Task.detached { NetGuard.resolvesToBlocked(host) }.value
        }
        return blocked ? nil : url
    }

    private static func subtitleDisplayName(name: String, lang: String, format: String) -> String {
        if !name.isEmpty { return name }
        let base: String = switch lang.lowercased() {
        case "zh", "zh-cn", "zh-hans", "chi", "zho": "简体中文"
        case "zh-tw", "zh-hant", "zh-hk": "繁体中文"
        case "en", "en-us", "eng": "English"
        case "ja", "jpn": "日本語"
        case "ko", "kor": "한국어"
        default: lang.isEmpty ? "外挂字幕" : lang
        }
        return format.isEmpty ? base : "\(base) (\(format.uppercased()))"
    }

    private static func parseSubtitles(_ raw: Any?, defaultHeaders: [String: String], pluginID: String) async -> [HGSubtitle] {
        guard let list = raw as? [[String: Any]], !list.isEmpty else { return [] }
        var out: [HGSubtitle] = []
        for item in list.prefix(20) {
            let u = PluginOut.url(item["url"])
            guard let url = await validatedPublicPlaybackURL(u) else {
                PluginLog.add(pluginID, "✕ 丢弃非公网 HTTPS 的字幕地址 \(URL(string: u)?.host ?? u.prefix(40).description)")
                continue
            }
            let lang = PluginOut.s(item["lang"], max: 24).nilIfEmpty ?? PluginOut.s(item["language"], max: 24).nilIfEmpty
            let rawFmt = PluginOut.s(item["format"], max: 16).lowercased()
            let extFmt = ["vtt", "srt", "ass", "ssa"].contains(url.pathExtension.lowercased()) ? url.pathExtension.lowercased() : ""
            let fmt = rawFmt.isEmpty ? extFmt : rawFmt
            let rawName = PluginOut.s(item["name"], max: 60).nilIfEmpty
                ?? PluginOut.s(item["label"], max: 60).nilIfEmpty
                ?? PluginOut.s(item["title"], max: 60).nilIfEmpty
                ?? ""
            let name = subtitleDisplayName(name: rawName, lang: lang ?? "", format: fmt)
            var hdrs = defaultHeaders
            for (k, v) in PluginOut.headers(item["headers"]) { hdrs[k] = v }
            out.append(HGSubtitle(name: name, url: u, language: lang, format: fmt.nilIfEmpty, headers: hdrs))
        }
        return PluginOut.unique(out) { $0.url }
    }

    func resolve(_ s: HGSeries, _ ep: HGEpisode) async throws -> HGResolvedVideo {
        let o = try await PluginRuntime.call(pluginID, "play", ["line": ep.page ?? "", "episodeId": ep.vid, "id": s.seriesId]) as? [String: Any] ?? [:]
        guard let rec = PluginStore.snapshot(pluginID) else { throw ProviderError.invalid("插件未安装") }
        let defaultUA = rec.learnedUA ?? PluginHostContext.defaultUA
        let topSubtitles = await Self.parseSubtitles(o["subtitles"], defaultHeaders: ["User-Agent": defaultUA], pluginID: pluginID)
        let rawStreams: [[String: Any]] = {
            if let list = o["streams"] as? [[String: Any]], !list.isEmpty { return list }
            if !PluginOut.url(o["url"]).isEmpty { return [o] }
            return []
        }()
        var streams: [HGStream] = []
        for (i, st) in rawStreams.prefix(12).enumerated() {
            let u = PluginOut.url(st["url"])
            // Session-authorized playback URLs: allow any public HTTPS-443 CDN host (including public
            // IP-literal nodes with valid IP TLS certs) while enforcing strict scheme/port/credential/
            // non-private-IP/public-DNS SSRF guards.
            guard let url = await Self.validatedPublicPlaybackURL(u) else {
                PluginLog.add(pluginID, "✕ 丢弃非公网 HTTPS / 内网的流地址 \(URL(string: u)?.host ?? u.prefix(40).description)")
                continue
            }
            let host = url.host ?? ""
            let rawFmt = PluginOut.s(st["format"], max: 32).lowercased()
            let urlContainer = MediaContainer.from(url: url)
            let fmt = rawFmt.isEmpty ? (urlContainer == .hls ? "hls" : (urlContainer == .mp4 ? "mp4" : "")) : rawFmt
            var key = PluginOut.s(st["key"], max: 64)
            var inlineManifest: String? = nil
            if let rawManifest = st["hlsManifest"] as? String, rawManifest.contains("#EXTM3U"), rawManifest.utf8.count <= (2 << 20) {
                inlineManifest = rawManifest
            } else if let hlsObj = st["hls"] as? [String: Any] {
                if let m = hlsObj["manifest"] as? String, m.contains("#EXTM3U"), m.utf8.count <= (2 << 20) {
                    inlineManifest = m
                }
                if key.isEmpty, let keysMap = hlsObj["keys"] as? [String: Any],
                   let firstB64 = keysMap.values.compactMap({ $0 as? String }).first,
                   let kd = Data(base64Encoded: firstB64), kd.count == 16 {
                    key = Bytes.hex(Array(kd))
                }
            }
            let kind: MediaKind = {
                if fmt == "cenc" { return .mp4Cenc }
                if fmt == "hls" || fmt == "m3u8" || inlineManifest != nil { return key.isEmpty ? .hls : .hlsAES }
                return key.isEmpty ? .mp4Clear : .mp4Cenc
            }()
            var h = PluginOut.headers(st["headers"])
            if h["User-Agent"] == nil { h["User-Agent"] = defaultUA }
            let mimeHint: String? = {
                if fmt == "hls" || fmt == "m3u8" || inlineManifest != nil { return "application/x-mpegURL" }
                if fmt == "mp4" { return "video/mp4" }
                if fmt == "flv" { return "video/x-flv" }
                if fmt == "ts" || fmt == "mpegts" { return "video/mp2t" }
                if fmt == "dash" || fmt == "mpd" { return "application/dash+xml" }
                if !fmt.isEmpty && fmt != "cenc" { return fmt }
                return nil
            }()
            let streamSubtitles = await Self.parseSubtitles(st["subtitles"], defaultHeaders: h, pluginID: pluginID)
            let mergedSubtitles = PluginOut.unique(streamSubtitles + topSubtitles) { $0.url }
            streams.append(HGStream(streamId: "p\(i)", quality: PluginOut.s(st["name"], max: 40).nonEmptyOr(host), url: u, key: key,
                                    kind: kind, headers: h, subtitles: mergedSubtitles, format: mimeHint, hlsManifest: inlineManifest))
        }
        guard let first = streams.first else { throw ProviderError.upstream("插件没有返回可播放的公网 HTTPS 地址") }
        let danmakuURL = PluginDanmaku.capturePlayDanmaku(
            raw: o["danmaku"],
            pluginID: pluginID,
            seriesId: s.seriesId,
            vid: ep.vid,
            rec: rec
        )
        return HGResolvedVideo(vid: ep.vid, url: first.url, key: nil, duration: nil, expiresAt: (o["expiresAt"] as? Int), err: nil, streams: streams,
                               danmaku: danmakuURL)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Generic Plugin Account & Cloud Sync (idj1 optional auth/account exports)

struct PluginAccountProfile: Codable, Equatable {
    var id: String = ""
    var nickname: String
    var avatarUrl: String = ""
    var subtitle: String = ""
}

struct PluginQrSession: @unchecked Sendable {
    let pluginID: String
    let token: String
    let qrImageBase64: String?
    let qrUrl: String?
    let expiresIn: Int
    let extra: [String: Any]
}

enum PluginQrStatus: Equatable {
    case waiting
    case scanned
    case confirmed
    case expired
    case failed(String)
}

/// Manages login sessions and cloud watch-history / favorite sync generically for ANY installed idj1 plugin
/// declaring `permissions.login: true`. Contains zero site-specific logic.
@MainActor
final class PluginAccountManager: ObservableObject {
    static let shared = PluginAccountManager()

    private static let profilesKey = "stv.plugin.account.profiles"
    private static let reportThrottle: TimeInterval = 30
    private static let pullThrottle: TimeInterval = 120

    @Published private(set) var profiles: [String: PluginAccountProfile] = [:]
    @Published private(set) var lastSyncNote: [String: String] = [:]
    @Published private(set) var syncing: Set<String> = []

    private var lastReportedAt: [String: Date] = [:]
    private var lastPullAt: [String: Date] = [:]

    private init() {
        reloadFromDefaults()
    }

    func reloadFromDefaults() {
        if let d = UserDefaults.standard.data(forKey: Self.profilesKey),
           let map = try? JSONDecoder().decode([String: PluginAccountProfile].self, from: d) {
            profiles = map
        } else {
            profiles = [:]
        }
    }

    func mergeProfiles(_ incoming: [String: PluginAccountProfile]) {
        guard !incoming.isEmpty else { return }
        var changed = false
        for (pid, prof) in incoming where !prof.nickname.isEmpty {
            if profiles[pid] == nil {
                profiles[pid] = prof
                changed = true
            }
        }
        if changed { persistProfiles() }
    }

    private func persistProfiles() {
        if let d = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(d, forKey: Self.profilesKey)
        }
    }

    func profile(for pluginID: String) -> PluginAccountProfile? { profiles[pluginID] }
    func isLoggedIn(_ pluginID: String) -> Bool { profiles[pluginID] != nil }

    func supportsQrLogin(_ pluginID: String) -> Bool {
        guard let rec = PluginStore.snapshot(pluginID), rec.manifest.allowsLogin else { return false }
        return PluginRuntime.supportsCapability(pluginID, "authQrStart")
            && PluginRuntime.supportsCapability(pluginID, "authQrPoll")
    }

    func loginURL(for pluginID: String) -> URL? {
        guard let rec = PluginStore.snapshot(pluginID), rec.manifest.allowsLogin else { return nil }
        if let raw = rec.manifest.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty, let u = URL(string: raw) {
            return u
        }
        if let host = rec.manifest.httpDomains.first(where: { !$0.hasPrefix("*.") }) {
            return URL(string: "https://\(host)/")
        }
        return nil
    }

    func onPluginRemoved(_ pluginID: String) {
        profiles.removeValue(forKey: pluginID)
        lastSyncNote.removeValue(forKey: pluginID)
        syncing.remove(pluginID)
        persistProfiles()
    }

    func onPluginDataCleared(_ pluginID: String) {
        profiles.removeValue(forKey: pluginID)
        lastSyncNote.removeValue(forKey: pluginID)
        persistProfiles()
    }

    func setFallbackProfile(_ pluginID: String, nickname: String, avatarUrl: String = "", subtitle: String = "已登录") {
        let cleanNick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanNick.isEmpty else { return }
        let existing = profiles[pluginID]
        profiles[pluginID] = PluginAccountProfile(
            id: existing?.id ?? "",
            nickname: cleanNick,
            avatarUrl: avatarUrl.isEmpty ? (existing?.avatarUrl ?? "") : avatarUrl,
            subtitle: subtitle
        )
        persistProfiles()
    }

    func startQrLogin(_ pluginID: String) async throws -> PluginQrSession {
        let o = try await PluginRuntime.call(pluginID, "authQrStart", [:], timeout: 15, countWatchdog: false) as? [String: Any] ?? [:]
        let token = PluginOut.s(o["token"], max: 500)
        var rawImg = (o["qrImage"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let img = rawImg, let comma = img.range(of: "base64,") {
            rawImg = String(img[comma.upperBound...])
        }
        let qrUrl = PluginOut.url(o["qrUrl"]).nilIfEmpty
        guard !token.isEmpty || rawImg?.isEmpty == false || qrUrl != nil else {
            throw PluginError.runtime(code: "E_PARSE", message: "插件未返回有效的登录二维码")
        }
        return PluginQrSession(
            pluginID: pluginID,
            token: token,
            qrImageBase64: rawImg?.isEmpty == false ? rawImg : nil,
            qrUrl: qrUrl,
            expiresIn: max(30, (o["expiresIn"] as? NSNumber)?.intValue ?? 180),
            extra: (o["extra"] as? [String: Any]) ?? [:]
        )
    }

    func pollQrLogin(_ session: PluginQrSession) async -> PluginQrStatus {
        do {
            let o = try await PluginRuntime.call(
                session.pluginID,
                "authQrPoll",
                ["token": session.token, "extra": session.extra],
                timeout: 15,
                countWatchdog: false
            ) as? [String: Any] ?? [:]
            let st = PluginOut.s(o["status"], max: 32).lowercased()
            let msg = PluginOut.s(o["message"], max: 200)
            switch st {
            case "waiting": return .waiting
            case "scanned": return .scanned
            case "confirmed": return .confirmed
            case "expired": return .expired
            default: return .failed(msg.isEmpty ? "登录状态异常" : msg)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    @discardableResult
    func refreshProfile(_ pluginID: String, pullAfter: Bool = true) async -> PluginAccountProfile? {
        guard let rec = PluginStore.snapshot(pluginID), rec.enabled, rec.manifest.allowsLogin else { return nil }
        guard PluginRuntime.supportsCapability(pluginID, "accountProfile") || PluginRuntime.supportsCapability(pluginID, "account") else {
            return profiles[pluginID]
        }
        syncing.insert(pluginID)
        defer { syncing.remove(pluginID) }
        do {
            let o = try await PluginRuntime.call(pluginID, "accountProfile", [:], timeout: 15, countWatchdog: false) as? [String: Any] ?? [:]
            let loggedIn = (o["loggedIn"] as? Bool) ?? false
            let nick = PluginOut.s(o["nickname"] ?? o["name"], max: 80)
            if loggedIn, !nick.isEmpty {
                let rawAvatar = PluginOut.url(o["avatar"] ?? o["avatarUrl"])
                let avatar = rawAvatar.isEmpty ? "" : PluginMedia.ref(plugin: pluginID, url: rawAvatar)
                let prof = PluginAccountProfile(
                    id: PluginOut.s(o["id"], max: 120),
                    nickname: nick,
                    avatarUrl: avatar,
                    subtitle: PluginOut.s(o["subtitle"], max: 120)
                )
                profiles[pluginID] = prof
                persistProfiles()
                if pullAfter {
                    Task { await self.syncAccount(pluginID, force: false) }
                }
                return prof
            } else if o["loggedIn"] as? Bool == false {
                profiles.removeValue(forKey: pluginID)
                persistProfiles()
                return nil
            }
        } catch {
            PluginLog.add(pluginID, "账号状态刷新失败：\(error.localizedDescription)")
        }
        return profiles[pluginID]
    }

    func syncAccount(_ pluginID: String, force: Bool = false) async {
        guard isLoggedIn(pluginID) else { return }
        let now = Date()
        if !force, let prev = lastPullAt[pluginID], now.timeIntervalSince(prev) < Self.pullThrottle { return }
        lastPullAt[pluginID] = now
        syncing.insert(pluginID)
        defer { syncing.remove(pluginID) }

        var syncedHist = 0
        var syncedFav = 0
        var firstErr: String?
        let src = DramaSource.plugin(pluginID)

        if PluginRuntime.supportsCapability(pluginID, "accountHistory") || PluginRuntime.supportsCapability(pluginID, "account") {
            do {
                let o = try await PluginRuntime.call(pluginID, "accountHistory", ["page": 1], timeout: 20, countWatchdog: false) as? [String: Any] ?? [:]
                let rawItems = Array(((o["items"] as? [[String: Any]]) ?? []).prefix(200))
                var cloudProgress: [WatchProgress] = []
                for (idx, it) in rawItems.enumerated() {
                    let sid = PluginOut.s(it["seriesId"] ?? it["id"], max: 120)
                    let title = PluginOut.s(it["title"], max: 200)
                    guard !sid.isEmpty, !ContentFilter.isBlocked([title]) else { continue }
                    let rawCover = PluginOut.url(it["cover"])
                    let cover = rawCover.isEmpty ? "" : PluginMedia.ref(plugin: pluginID, url: rawCover)
                    let ep = max(1, (it["episodeNumber"] as? NSNumber)?.intValue ?? 1)
                    let epCount = (it["episodeCount"] as? NSNumber)?.intValue ?? 0
                    let posMs = (it["positionMs"] as? NSNumber)?.doubleValue ?? 0
                    let durMs = (it["durationMs"] as? NSNumber)?.doubleValue ?? 0
                    let updMs = (it["updatedAtMs"] as? NSNumber)?.doubleValue ?? 0
                    let updatedAt = LibraryStore.cloudHistoryDate(rawUpdatedAtMs: updMs, index: idx, total: rawItems.count)
                    let series = HGSeries(source: src, seriesId: sid, title: title.isEmpty ? sid : title, cover: cover, episodeCount: epCount)
                    cloudProgress.append(WatchProgress(series: series, episodeIndex: max(0, ep - 1), episodeNumber: ep,
                                                       seconds: max(0, posMs / 1000.0), duration: max(0, durMs / 1000.0), updatedAt: updatedAt))
                }
                if !cloudProgress.isEmpty {
                    syncedHist = LibraryStore.shared.mergeCloudWatchHistory(cloudProgress, restoreCleared: force)
                }
            } catch {
                firstErr = error.localizedDescription
                PluginLog.add(pluginID, "拉取观看历史失败：\(error.localizedDescription)")
            }
        }

        if PluginRuntime.supportsCapability(pluginID, "accountFavorites") || PluginRuntime.supportsCapability(pluginID, "account") {
            do {
                let o = try await PluginRuntime.call(pluginID, "accountFavorites", ["page": 1], timeout: 20, countWatchdog: false) as? [String: Any] ?? [:]
                let rawItems = (o["items"] as? [[String: Any]]) ?? []
                var cloudFavs: [(HGSeries, Int64)] = []
                for it in rawItems.prefix(200) {
                    let sid = PluginOut.s(it["id"] ?? it["seriesId"], max: 120)
                    let title = PluginOut.s(it["title"], max: 200)
                    guard !sid.isEmpty, !title.isEmpty, !ContentFilter.isBlocked([title]) else { continue }
                    let rawCover = PluginOut.url(it["cover"])
                    let cover = rawCover.isEmpty ? "" : PluginMedia.ref(plugin: pluginID, url: rawCover)
                    let epCount = (it["episodeCount"] as? NSNumber)?.intValue ?? 0
                    let updMs = (it["updatedAtMs"] as? NSNumber)?.intValue ?? 0
                    let series = HGSeries(source: src, seriesId: sid, title: title, cover: cover,
                                          subtitle: PluginOut.s(it["remarks"], max: 40).nilIfEmpty, episodeCount: epCount)
                    cloudFavs.append((series, Int64(updMs)))
                }
                if !cloudFavs.isEmpty {
                    syncedFav = LibraryStore.shared.mergeCloudFavorites(cloudFavs, restoreCleared: force)
                }
            } catch {
                if firstErr == nil { firstErr = error.localizedDescription }
                PluginLog.add(pluginID, "拉取云端收藏失败：\(error.localizedDescription)")
            }
        }

        var syncedPlaylists = 0
        if PluginRuntime.supportsCapability(pluginID, "accountPlaylists") {
            let count = await MusicStore.shared.syncCloudPlaylists()
            syncedPlaylists = count
        }

        // 小说：官方书架 + 阅读进度（SPEC_ZH §6.6）。它自己的 note 更具体，先留底再合并。
        var syncedNovel = 0
        if PluginRuntime.supportsCapability(pluginID, "accountBookshelf") {
            syncedNovel = await syncNovelShelf(pluginID, force: force)
        }
        let novelNote = syncedNovel > 0 ? nil : lastSyncNote[pluginID]

        if syncedHist > 0 || syncedFav > 0 || syncedPlaylists > 0 || syncedNovel > 0 {
            var parts: [String] = []
            if syncedHist > 0 { parts.append("历史 \(syncedHist) 条") }
            if syncedFav > 0 { parts.append("收藏 \(syncedFav) 条") }
            if syncedPlaylists > 0 { parts.append("歌单 \(syncedPlaylists) 个") }
            if syncedNovel > 0 { parts.append("小说进度 \(syncedNovel) 本") }
            lastSyncNote[pluginID] = "已同步 " + parts.joined(separator: " · ")
        } else if let novelNote, !novelNote.isEmpty {
            lastSyncNote[pluginID] = novelNote
        } else if let err = firstErr, force {
            lastSyncNote[pluginID] = "同步未生效：\(err)"
        } else if force {
            lastSyncNote[pluginID] = "已是最新状态"
        }
    }

    /// Pulls cloud history & favorites for all logged-in account plugins (throttled unless `force == true`).
    func syncAllLoggedIn(force: Bool = false) async {
        let ids = profiles.keys.sorted()
        for pid in ids where isLoggedIn(pid) {
            let supports = PluginRuntime.supportsCapability(pid, "accountFavorites")
                || PluginRuntime.supportsCapability(pid, "accountHistory")
                || PluginRuntime.supportsCapability(pid, "account")
            if supports {
                await syncAccount(pid, force: force)
            }
        }
    }

    func reportProgressAsync(
        pluginID: String,
        seriesId: String,
        episodeId: String,
        episodeNumber: Int,
        positionMs: Int64,
        durationMs: Int64,
        accumulatedMs: Int64,
        force: Bool = false
    ) {
        guard isLoggedIn(pluginID), !seriesId.isEmpty, episodeNumber > 0, positionMs > 0 else { return }
        guard PluginRuntime.supportsCapability(pluginID, "accountReportProgress") || PluginRuntime.supportsCapability(pluginID, "account") else { return }
        let key = "\(pluginID):\(seriesId):\(episodeId)"
        let now = Date()
        if !force, let prev = lastReportedAt[key], now.timeIntervalSince(prev) < Self.reportThrottle { return }
        lastReportedAt[key] = now
        Task { [weak self] in
            do {
                let o = try await PluginRuntime.call(pluginID, "accountReportProgress", [
                    "seriesId": seriesId,
                    "episodeId": episodeId,
                    "episodeNumber": episodeNumber,
                    "positionMs": positionMs,
                    "durationMs": durationMs,
                    "accumulatedMs": max(1000, accumulatedMs),
                ], timeout: 15, countWatchdog: false) as? [String: Any] ?? [:]
                let ok = (o["ok"] as? Bool) ?? false
                let msg = PluginOut.s(o["message"], max: 120)
                await MainActor.run {
                    if ok {
                        self?.lastSyncNote[pluginID] = msg.isEmpty ? "已同步第 \(episodeNumber) 集" : msg
                    } else if !msg.isEmpty {
                        self?.lastSyncNote[pluginID] = "同步未生效（\(msg)）"
                    }
                }
            } catch {
                PluginLog.add(pluginID, "上报进度失败：\(error.localizedDescription)")
            }
        }
    }

    func syncFavoriteAsync(pluginID: String, seriesId: String, favorite: Bool) {
        guard isLoggedIn(pluginID), !seriesId.isEmpty else { return }
        guard PluginRuntime.supportsCapability(pluginID, "accountSetFavorite") || PluginRuntime.supportsCapability(pluginID, "account") else { return }
        Task {
            do {
                _ = try await PluginRuntime.call(pluginID, "accountSetFavorite", [
                    "seriesId": seriesId,
                    "favorite": favorite,
                ], timeout: 15, countWatchdog: false)
            } catch {
                PluginLog.add(pluginID, "同步收藏失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: Novel shelf & reading progress (idj1 `type: "novel"`, SPEC_ZH §6.6)

    func supportsNovelShelf(_ pluginID: String) -> Bool {
        guard let rec = PluginStore.snapshot(pluginID), rec.enabled, rec.manifest.allowsLogin else { return false }
        return PluginRuntime.supportsCapability(pluginID, "accountBookshelf")
    }

    /// Pulls the site's official bookshelf and merges it into the local shelf (LWW tombs stay authoritative).
    /// Returns how many local books adopted a newer cloud read position.
    @discardableResult
    func syncNovelShelf(_ pluginID: String, force: Bool = false) async -> Int {
        guard isLoggedIn(pluginID), supportsNovelShelf(pluginID) else { return 0 }
        let key = "novel:\(pluginID)"
        let now = Date()
        if !force, let prev = lastPullAt[key], now.timeIntervalSince(prev) < Self.pullThrottle { return 0 }
        lastPullAt[key] = now
        syncing.insert(pluginID)
        defer { syncing.remove(pluginID) }
        do {
            let shelf = try await JSNovelProvider(pluginID: pluginID).bookshelf()
            let applied = NovelStore.shared.mergeCloudShelf(pluginID: pluginID, items: shelf.items)
            let cloudOnly = NovelStore.shared.cloudShelfRows(pluginID: pluginID).count
            if applied > 0 || cloudOnly > 0 {
                var parts: [String] = []
                if applied > 0 { parts.append("进度 \(applied) 本") }
                if cloudOnly > 0 { parts.append("云端待加入 \(cloudOnly) 本") }
                lastSyncNote[pluginID] = "已同步 " + parts.joined(separator: " · ")
            } else {
                lastSyncNote[pluginID] = "云端书架已是最新"
            }
            return applied
        } catch {
            // Never swallow: the shelf UI shows this note so a weak Web session is visible.
            lastSyncNote[pluginID] = "同步未生效：\(error.localizedDescription)"
            PluginLog.add(pluginID, "拉取云端书架失败：\(error.localizedDescription)")
            return 0
        }
    }

    /// Mirrors a local add/remove to the site bookshelf. Local state wins; failures only leave a sync note.
    func syncNovelShelfItemAsync(pluginID: String, bookID: String, inShelf: Bool, groupID: String? = nil) {
        guard isLoggedIn(pluginID), !bookID.isEmpty else { return }
        guard PluginRuntime.supportsCapability(pluginID, "accountSetBookshelf") else { return }
        Task { [weak self] in
            do {
                let msg = try await JSNovelProvider(pluginID: pluginID).setBookshelf(bookID: bookID, inShelf: inShelf, groupID: groupID)
                await MainActor.run {
                    if !msg.isEmpty { self?.lastSyncNote[pluginID] = msg }
                }
            } catch {
                await MainActor.run { self?.lastSyncNote[pluginID] = "云端书架未同步：\(error.localizedDescription)" }
                PluginLog.add(pluginID, "同步书架失败：\(error.localizedDescription)")
            }
        }
    }

    /// Throttled read-position upload (翻章 / 退出阅读器). `chapterIndex` is the 0-based TOC row.
    func reportNovelProgressAsync(pluginID: String, bookID: String, chapterID: String, chapterIndex: Int,
                                  ratio: Double, readAtMs: Int64, force: Bool = false) {
        guard isLoggedIn(pluginID), !bookID.isEmpty, !chapterID.isEmpty, chapterIndex >= 0 else { return }
        guard PluginRuntime.supportsCapability(pluginID, "accountReportNovelProgress") else { return }
        let key = "novel:\(pluginID):\(bookID):\(chapterID)"
        let now = Date()
        if !force, let prev = lastReportedAt[key], now.timeIntervalSince(prev) < Self.reportThrottle { return }
        lastReportedAt[key] = now
        Task { [weak self] in
            do {
                let msg = try await JSNovelProvider(pluginID: pluginID).reportProgress(
                    bookID: bookID, chapterID: chapterID, chapterIndex: chapterIndex,
                    ratio: ratio, readAtMs: readAtMs
                )
                await MainActor.run {
                    self?.lastSyncNote[pluginID] = msg.isEmpty ? "已同步第 \(chapterIndex + 1) 章" : msg
                }
            } catch {
                await MainActor.run { self?.lastSyncNote[pluginID] = "同步未生效（\(error.localizedDescription)）" }
                PluginLog.add(pluginID, "上报阅读进度失败：\(error.localizedDescription)")
            }
        }
    }

    func logout(_ pluginID: String) async {
        if PluginRuntime.supportsCapability(pluginID, "accountLogout") || PluginRuntime.supportsCapability(pluginID, "account") {
            _ = try? await PluginRuntime.call(pluginID, "accountLogout", [:], timeout: 10, countWatchdog: false)
        }
        profiles.removeValue(forKey: pluginID)
        lastSyncNote.removeValue(forKey: pluginID)
        lastPullAt.removeValue(forKey: pluginID)
        persistProfiles()
        PluginRuntime.clearCookies(pluginID)
        await PluginCF.removeStore(pluginID)
        if PluginStore.snapshot(pluginID)?.manifest.type == .music {
            _ = await MusicStore.shared.syncCloudPlaylists()
        }
    }
}

// MARK: - Generic idj1 Music Plugin Bridge (`type: "music"`)

/// Runs any installed `type: "music"` idj1 plugin inside the QuickJS sandbox and translates its
/// standard JSON payloads into `MusicTrack`, `MusicChart`, `MusicPlaylist`, `MusicArtistDetail`,
/// `MusicAlbumDetail`, `MusicLyricLine`, and validated `MusicProviderHub.ResolvedAudio`.
struct JSMusicProvider: Sendable {
    let pluginID: String

    private var pluginName: String {
        PluginStore.snapshot(pluginID)?.manifest.name ?? pluginID
    }

    private func mediaPolicy() -> DomainPolicy? {
        guard let rec = PluginStore.snapshot(pluginID) else { return nil }
        return DomainPolicy(rec.manifest.mediaDomains + rec.manifest.httpDomains + rec.extraDomains)
    }

    private func coverURL(_ raw: Any?) -> String {
        let u = PluginOut.url(raw)
        guard !u.isEmpty else { return "" }
        return u
    }

    private func parseTrack(_ o: [String: Any]) -> MusicTrack? {
        let songId = PluginOut.s(o["id"], max: 200)
        let title = PluginOut.s(o["title"] ?? o["name"], max: 200)
        guard !songId.isEmpty, !title.isEmpty else { return nil }
        let artist = PluginOut.s(o["artist"], max: 160).nonEmptyOr("未知歌手")
        let album = PluginOut.s(o["album"], max: 160)
        let cover = coverURL(o["cover"])
        let dur = (o["duration"] as? NSNumber)?.doubleValue ?? 0
        let quality = PluginOut.s(o["quality"], max: 40).nonEmptyOr("标准")
        let entRaw = PluginOut.s(o["entitlement"], max: 20).lowercased()
        let entitlement: MusicEntitlement = entRaw == "preview" ? .preview : (entRaw == "unavailable" ? .unavailable : .full)
        let directUrl = PluginOut.url(o["url"]).nilIfEmpty
        let headers = PluginOut.headers(o["headers"])
        let extraHash = PluginOut.s(o["extraHash"], max: 200).nilIfEmpty
        let artistId = PluginOut.s(o["artistId"], max: 120).nilIfEmpty
        let albumId = PluginOut.s(o["albumId"], max: 120).nilIfEmpty
        let lxPlatform = PluginOut.s(o["lxPlatform"], max: 20).lowercased().nilIfEmpty
        return MusicTrack(
            id: "plugin:\(pluginID):\(songId)",
            source: .plugin,
            sourceId: songId,
            title: title,
            artist: artist,
            album: album,
            coverURL: cover,
            durationSec: dur > 10_000 ? dur / 1000.0 : dur,
            qualityLabel: quality,
            entitlement: entitlement,
            streamURL: directUrl,
            streamHeaders: headers.isEmpty ? nil : headers,
            pluginId: pluginID,
            extraHash: extraHash,
            artistId: artistId,
            albumId: albumId,
            lxPlatform: lxPlatform
        )
    }

    private func parseTracks(_ raw: Any?, limit: Int = 200) -> [MusicTrack] {
        guard let arr = raw as? [[String: Any]] else { return [] }
        return PluginOut.unique(arr.prefix(limit).compactMap(parseTrack)) { $0.id }
    }

    func searchPage(_ query: String, page: Int = 1, limit: Int = 50) async -> (tracks: [MusicTrack], hasMore: Bool) {
        guard PluginRuntime.supportsCapability(pluginID, "search") else { return ([], false) }
        let effectivePage = max(1, page)
        let effectiveLimit = max(1, limit)
        guard let raw = try? await PluginRuntime.call(
            pluginID,
            "search",
            ["keyword": query, "page": effectivePage, "limit": effectiveLimit],
            timeout: 18
        ) else { return ([], false) }
        if let o = raw as? [String: Any] {
            let rawItems: Any? = o["items"] ?? o["songs"] ?? o["list"] ?? {
                if let arr = o["data"] as? [[String: Any]] { return arr }
                if let nested = o["data"] as? [String: Any] {
                    return nested["items"] ?? nested["songs"] ?? nested["list"]
                }
                return o["data"]
            }()
            let tracks = parseTracks(rawItems, limit: effectiveLimit)
            let hasMore: Bool
            if let explicit = o["hasMore"] as? Bool {
                hasMore = explicit
            } else if let isEnd = o["isEnd"] as? Bool {
                hasMore = !isEnd
            } else {
                hasMore = tracks.count >= min(effectiveLimit, 15)
            }
            return (tracks, hasMore && !tracks.isEmpty)
        }
        let tracks = parseTracks(raw, limit: effectiveLimit)
        return (tracks, tracks.count >= min(effectiveLimit, 15))
    }

    func search(_ query: String, limit: Int = 50) async -> [MusicTrack] {
        await searchPage(query, page: 1, limit: limit).tracks
    }

    func charts(limit: Int = 10) async -> [MusicChart] {
        guard PluginRuntime.supportsCapability(pluginID, "charts") else { return [] }
        guard let raw = try? await PluginRuntime.call(pluginID, "charts", ["limit": limit], timeout: 20) else { return [] }
        let arr: [[String: Any]] = (raw as? [String: Any])?["items"] as? [[String: Any]] ?? (raw as? [[String: Any]]) ?? []
        return arr.prefix(limit).compactMap { o -> MusicChart? in
            let cid = PluginOut.s(o["id"], max: 120)
            let name = PluginOut.s(o["name"], max: 120)
            guard !cid.isEmpty, !name.isEmpty else { return nil }
            let tracks = parseTracks(o["tracks"], limit: 100)
            var covers: [String] = []
            let mainCover = coverURL(o["cover"])
            if !mainCover.isEmpty { covers.append(mainCover) }
            for t in tracks where !t.coverURL.isEmpty && !covers.contains(t.coverURL) {
                covers.append(t.coverURL)
                if covers.count >= 4 { break }
            }
            return MusicChart(
                id: "plugin:\(pluginID):chart:\(cid)",
                source: .plugin,
                name: name,
                updateFrequency: PluginOut.s(o["subtitle"] ?? o["updateFrequency"], max: 60).nonEmptyOr(pluginName),
                updatedLabel: PluginOut.s(o["updatedLabel"], max: 60).nonEmptyOr("实时更新"),
                coverURLs: covers,
                previewTracks: Array(tracks.prefix(3)),
                tracks: tracks,
                pluginId: pluginID
            )
        }
    }

    private func parsePlaylistItems(_ arr: [[String: Any]], limit: Int) -> [MusicPlaylist] {
        arr.prefix(limit).compactMap { item -> MusicPlaylist? in
            let rid = PluginOut.s(item["id"], max: 120)
            let name = PluginOut.s(item["name"], max: 160)
            guard !rid.isEmpty, !name.isEmpty else { return nil }
            let tracks = parseTracks(item["tracks"], limit: 200)
            let cnt = (item["trackCount"] as? NSNumber)?.intValue ?? tracks.count
            let playCount = PluginOut.s(item["playCountText"], max: 40).nilIfEmpty
            let sub = PluginOut.s(item["subtitle"], max: 120).nonEmptyOr("\(pluginName)\(playCount.map { " · \($0)" } ?? "")")
            return MusicPlaylist(
                id: "plugin:\(pluginID):pl:\(rid)",
                name: name,
                subtitle: sub,
                tracks: tracks,
                coverURL: coverURL(item["cover"]).nilIfEmpty,
                source: .plugin,
                remoteId: rid,
                trackCountHint: cnt > 0 ? cnt : nil,
                playCountText: playCount,
                isSubscribed: item["isSubscribed"] as? Bool,
                pluginId: pluginID
            )
        }
    }

    func playlists(limit: Int = 12) async -> (playlists: [MusicPlaylist], personalized: Bool) {
        guard PluginRuntime.supportsCapability(pluginID, "playlists") else { return ([], false) }
        guard let o = try? await PluginRuntime.call(pluginID, "playlists", ["limit": limit], timeout: 20) as? [String: Any] else { return ([], false) }
        let personalized = (o["personalized"] as? Bool) ?? false
        let arr = (o["items"] as? [[String: Any]]) ?? []
        return (parsePlaylistItems(arr, limit: limit), personalized)
    }

    func searchPlaylists(_ keyword: String, page: Int = 1, limit: Int = 16) async -> [MusicPlaylist] {
        let q = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, PluginRuntime.supportsCapability(pluginID, "searchPlaylists") else { return [] }
        guard let raw = try? await PluginRuntime.call(
            pluginID,
            "searchPlaylists",
            ["keyword": q, "page": page, "limit": limit],
            timeout: 18
        ) else { return [] }
        let arr = (raw as? [String: Any])?["items"] as? [[String: Any]] ?? (raw as? [[String: Any]]) ?? []
        return parsePlaylistItems(arr, limit: limit)
    }

    func playlistDetail(id: String) async -> [MusicTrack] {
        guard PluginRuntime.supportsCapability(pluginID, "playlistDetail") else { return [] }
        guard let raw = try? await PluginRuntime.call(pluginID, "playlistDetail", ["id": id], timeout: 20) else { return [] }
        if let o = raw as? [String: Any] { return parseTracks(o["tracks"] ?? o["items"], limit: 500) }
        return parseTracks(raw, limit: 500)
    }

    func accountPlaylists() async -> [MusicPlaylist] {
        guard PluginRuntime.supportsCapability(pluginID, "accountPlaylists") else { return [] }
        guard let raw = try? await PluginRuntime.call(pluginID, "accountPlaylists", [:], timeout: 20, countWatchdog: false) else { return [] }
        let arr: [[String: Any]] = (raw as? [String: Any])?["items"] as? [[String: Any]] ?? (raw as? [[String: Any]]) ?? []
        return arr.prefix(100).compactMap { item -> MusicPlaylist? in
            let rid = PluginOut.s(item["id"], max: 120)
            let name = PluginOut.s(item["name"], max: 160)
            guard !rid.isEmpty, !name.isEmpty else { return nil }
            let tracks = parseTracks(item["tracks"], limit: 300)
            let cnt = (item["trackCount"] as? NSNumber)?.intValue ?? tracks.count
            return MusicPlaylist(
                id: "cloud:plugin:\(pluginID):\(rid)",
                name: name,
                subtitle: PluginOut.s(item["subtitle"], max: 120).nonEmptyOr("\(pluginName) · 云端歌单\(cnt > 0 ? " · \(cnt) 首" : "")"),
                tracks: tracks,
                coverURL: coverURL(item["cover"]).nilIfEmpty,
                source: .plugin,
                remoteId: rid,
                trackCountHint: cnt > 0 ? cnt : nil,
                isSubscribed: item["isSubscribed"] as? Bool,
                pluginId: pluginID
            )
        }
    }

    func daily(limit: Int = 30) async -> (tracks: [MusicTrack], personalized: Bool) {
        guard PluginRuntime.supportsCapability(pluginID, "daily") else { return ([], false) }
        guard let o = try? await PluginRuntime.call(pluginID, "daily", ["limit": limit], timeout: 20) as? [String: Any] else { return ([], false) }
        return (parseTracks(o["items"], limit: limit), (o["personalized"] as? Bool) ?? false)
    }

    func fm(limit: Int = 15) async -> (tracks: [MusicTrack], personalized: Bool, sourceLabel: String) {
        guard PluginRuntime.supportsCapability(pluginID, "fm") else { return ([], false, "私人 FM") }
        guard let o = try? await PluginRuntime.call(pluginID, "fm", ["limit": limit], timeout: 20) as? [String: Any] else { return ([], false, "私人 FM") }
        let label = PluginOut.s(o["sourceLabel"], max: 60).nonEmptyOr("\(pluginName) 私人 FM")
        return (parseTracks(o["items"], limit: limit), (o["personalized"] as? Bool) ?? false, label)
    }

    func lyrics(for track: MusicTrack) async -> [MusicLyricLine] {
        guard PluginRuntime.supportsCapability(pluginID, "lyrics") else { return [] }
        guard let raw = try? await PluginRuntime.call(
            pluginID, "lyrics",
            ["id": track.sourceId, "title": track.title, "artist": track.artist, "extraHash": track.extraHash ?? ""],
            timeout: 12
        ) else { return [] }
        if let str = raw as? String, !str.isEmpty {
            return MusicLyricsParser.parse(lrc: str)
        }
        if let o = raw as? [String: Any] {
            let lrc = (o["lrc"] as? String) ?? (o["lyric"] as? String) ?? ""
            let t = (o["tlyric"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let r = (o["romalrc"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if !lrc.isEmpty { return MusicLyricsParser.parse(lrc: lrc, translation: t, romaji: r) }
        }
        return []
    }

    func artist(id: String?, name: String) async -> MusicArtistDetail? {
        guard PluginRuntime.supportsCapability(pluginID, "artist") else { return nil }
        guard let o = try? await PluginRuntime.call(pluginID, "artist", ["id": id ?? "", "name": name], timeout: 18) as? [String: Any] else { return nil }
        let songs = parseTracks(o["hotSongs"] ?? o["tracks"], limit: 100)
        let albums = ((o["albums"] as? [[String: Any]]) ?? []).prefix(50).compactMap { a -> MusicAlbumSummary? in
            let aid = PluginOut.s(a["id"], max: 120)
            let aname = PluginOut.s(a["name"], max: 160)
            guard !aname.isEmpty else { return nil }
            return MusicAlbumSummary(
                id: aid.isEmpty ? aname : aid,
                name: aname,
                artist: PluginOut.s(a["artist"], max: 120).nonEmptyOr(name),
                artistId: id,
                source: .plugin,
                coverURL: coverURL(a["cover"]),
                yearText: PluginOut.s(a["yearText"], max: 30).nilIfEmpty,
                trackCount: (a["trackCount"] as? NSNumber)?.intValue ?? 0
            )
        }
        guard !songs.isEmpty || !albums.isEmpty || !(o["bio"] as? String ?? "").isEmpty else { return nil }
        return MusicArtistDetail(
            id: PluginOut.s(o["id"], max: 120).nonEmptyOr(id ?? name),
            name: PluginOut.s(o["name"], max: 160).nonEmptyOr(name),
            source: .plugin,
            coverURL: coverURL(o["cover"]).nonEmptyOr(songs.first?.coverURL ?? ""),
            bio: PluginOut.s(o["bio"], max: 3000),
            hotSongs: songs,
            albums: albums
        )
    }

    func album(id: String?, name: String, artist: String) async -> MusicAlbumDetail? {
        guard PluginRuntime.supportsCapability(pluginID, "album") else { return nil }
        guard let o = try? await PluginRuntime.call(pluginID, "album", ["id": id ?? "", "name": name, "artist": artist], timeout: 18) as? [String: Any] else { return nil }
        let songs = parseTracks(o["tracks"] ?? o["items"], limit: 200)
        guard !songs.isEmpty else { return nil }
        return MusicAlbumDetail(
            id: PluginOut.s(o["id"], max: 120).nonEmptyOr(id ?? name),
            name: PluginOut.s(o["name"], max: 160).nonEmptyOr(name),
            artist: PluginOut.s(o["artist"], max: 160).nonEmptyOr(artist),
            artistId: PluginOut.s(o["artistId"], max: 120).nilIfEmpty,
            source: .plugin,
            coverURL: coverURL(o["cover"]).nonEmptyOr(songs.first?.coverURL ?? ""),
            releaseDate: PluginOut.s(o["releaseDate"], max: 40).nilIfEmpty,
            company: PluginOut.s(o["company"], max: 120).nilIfEmpty,
            description: PluginOut.s(o["description"], max: 3000),
            tracks: songs
        )
    }

    func play(track: MusicTrack, quality: MusicAudioQuality) async -> MusicProviderHub.ResolvedAudio? {
        guard PluginStore.snapshot(pluginID) != nil else { return nil }
        guard let o = try? await PluginRuntime.call(
            pluginID, "play",
            [
                "id": track.sourceId,
                "title": track.title,
                "artist": track.artist,
                "quality": quality.rawValue,
                "extraHash": track.extraHash ?? "",
            ],
            timeout: 20
        ) as? [String: Any] else { return nil }

        var candidates: [(url: String, headers: [String: String], q: String, ent: MusicEntitlement)] = []
        let topUrl = PluginOut.url(o["url"])
        if !topUrl.isEmpty {
            let entRaw = PluginOut.s(o["entitlement"], max: 20).lowercased()
            let ent: MusicEntitlement = entRaw == "preview" ? .preview : .full
            candidates.append((topUrl, PluginOut.headers(o["headers"]), PluginOut.s(o["quality"], max: 40), ent))
        }
        for st in ((o["streams"] as? [[String: Any]]) ?? []).prefix(8) {
            let u = PluginOut.url(st["url"])
            guard !u.isEmpty else { continue }
            let entRaw = PluginOut.s(st["entitlement"], max: 20).lowercased()
            let ent: MusicEntitlement = entRaw == "preview" ? .preview : .full
            candidates.append((u, PluginOut.headers(st["headers"]), PluginOut.s(st["quality"] ?? st["name"], max: 40), ent))
        }

        for cand in candidates {
            guard let url = URL(string: cand.url), let host = url.host,
                  (url.scheme == "https" || url.scheme == "http"),
                  url.user == nil, url.password == nil,
                  (url.port == nil || url.port == 443 || url.port == 80),
                  !NetGuard.isIPLiteral(host) else {
                PluginLog.add(pluginID, "✕ 丢弃非法音乐流地址 \(URL(string: cand.url)?.host ?? "")")
                continue
            }
            let blocked = await Task.detached { NetGuard.resolvesToBlocked(host) }.value
            if blocked {
                PluginLog.add(pluginID, "✕ 拦截内网音乐流地址 \(host)")
                continue
            }
            let qLabel = cand.q.isEmpty ? "\(quality.label) · \(pluginName)" : "\(cand.q) · \(pluginName)"
            return MusicProviderHub.ResolvedAudio(
                url: url,
                headers: cand.headers,
                qualityLabel: qLabel,
                entitlement: cand.ent,
                actualSource: .plugin,
                isCached: false
            )
        }
        return nil
    }
}
