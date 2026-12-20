import Foundation
import Combine
import CryptoKit

/// One installed plugin (index entry). Files live in `Application Support/Plugins/<id>/`.
struct InstalledPlugin: Codable, Hashable, Identifiable {
    var manifest: PluginManifest
    var enabled: Bool = true
    /// Hashes pinned at install time; the runtime refuses to load files that no longer match.
    var fileHashes: [String: String]
    /// Author key pinned on first signed install (TOFU); later updates must be signed by it.
    var publicKey: String?
    var origin: String
    var installedAt = Date()
    var updatedAt = Date()
    /// Domains the user granted on top of the manifest (e.g. a new 18comic mirror).
    var extraDomains: [String] = []
    var settings: [String: String] = [:]
    var learnedUA: String?
    var failures = 0
    var disabledReason: String?
    var cachedCategories: [PluginCategory] = []
    /// Exported functions discovered at install/load time (e.g. `danmaku`, even if omitted from `manifest.capabilities`).
    var exported: [String]? = nil
    var id: String { manifest.id }
}

struct PluginCategory: Codable, Hashable { var id: String; var name: String; var isRank: Bool = false; var group: String? = nil; var isHome: Bool? = nil }

/// `.idjplugin` file = JSON bundle (no zip): `{ "manifest": {...}, "files": { "main.js": "..." } }`.
struct PluginBundle: Codable { var manifest: PluginManifest; var files: [String: String] }

/// Everything the install / update prompt needs.
struct PendingInstall: Identifiable {
    var manifest: PluginManifest
    var source: String
    var fileHash: String
    var origin: String
    var existing: InstalledPlugin?
    var diff: PermissionDiff?
    var signedBy: String?
    var exported: [String] = []
    var id: String { manifest.id + "@" + manifest.version }
    var isUpdate: Bool { existing != nil }
}

/// A subscription list: `{ "name": "...", "plugins": [ { "id", "name", "manifest", "type", "adult", "version", "description" } ] }`.
struct PluginSubscription: Codable, Hashable, Identifiable {
    struct Entry: Codable, Hashable, Identifiable {
        var id: String
        var name: String
        var manifest: String
        var type: String?
        var adult: Bool?
        var version: String?
        var description: String?
    }
    var url: String
    var name: String = ""
    var plugins: [Entry] = []
    var fetchedAt: Date?
    var error: String?
    var id: String { url }
}

@MainActor
final class PluginStore: ObservableObject {
    static let shared = PluginStore()

    @Published private(set) var plugins: [InstalledPlugin] = []
    @Published private(set) var subscriptions: [PluginSubscription] = []
    /// Bumped on every change so views that read static snapshots re-render.
    @Published private(set) var revision = 0

    // Lock-protected copy for non-main readers (providers, runtime, DramaSource.label …).
    nonisolated(unsafe) private static var snap: [String: InstalledPlugin] = [:]
    nonisolated private static let snapLock = NSLock()

    nonisolated static func snapshot(_ id: String) -> InstalledPlugin? { snapLock.lock(); defer { snapLock.unlock() }; return snap[id] }
    nonisolated static func allSnapshot() -> [InstalledPlugin] {
        snapLock.lock(); defer { snapLock.unlock() }
        return snap.values.sorted {
            if $0.manifest.adult != $1.manifest.adult { return !$0.manifest.adult }
            return $0.installedAt < $1.installedAt
        }
    }
    nonisolated static func videoSources() -> [DramaSource] {
        allSnapshot().filter { $0.enabled && [.video, .shortdrama, .live].contains($0.manifest.type) }.map { DramaSource.plugin($0.id) }
    }
    nonisolated static func videoPlugins(capability: String? = nil) -> [InstalledPlugin] {
        allSnapshot().filter { rec in
            guard rec.enabled, [.video, .shortdrama, .live].contains(rec.manifest.type) else { return false }
            guard let cap = capability else { return true }
            return PluginRuntime.supportsCapability(rec.id, cap)
        }
    }
    /// Enabled VOD-only plugins (`.video` / `.shortdrama`), excluding `.live` channels.
    /// Used where drama-episode matching / source-switching (`换源`) should not query live TV streams.
    nonisolated static func vodPlugins(capability: String? = nil) -> [InstalledPlugin] {
        allSnapshot().filter { rec in
            guard rec.enabled, [.video, .shortdrama].contains(rec.manifest.type) else { return false }
            guard let cap = capability else { return true }
            return PluginRuntime.supportsCapability(rec.id, cap)
        }
    }
    nonisolated static func vodSources(capability: String? = nil) -> [DramaSource] {
        vodPlugins(capability: capability).map { DramaSource.plugin($0.id) }
    }
    nonisolated static func comicSources() -> [MangaSourceID] {
        allSnapshot().filter { $0.enabled && $0.manifest.type == .comic }.map { MangaSourceID.plugin($0.id) }
    }
    /// Enabled `type: "novel"` plugins (`capability` filters e.g. `accountBookshelf`).
    nonisolated static func novelPlugins(capability: String? = nil) -> [InstalledPlugin] {
        allSnapshot().filter { rec in
            guard rec.enabled, rec.manifest.type == .novel else { return false }
            guard let cap = capability else { return true }
            return PluginRuntime.supportsCapability(rec.id, cap)
        }
    }
    nonisolated static func musicPlugins(capability: String? = nil) -> [InstalledPlugin] {
        allSnapshot().filter { rec in
            guard rec.enabled, rec.manifest.type == .music else { return false }
            guard let cap = capability else { return true }
            return PluginRuntime.supportsCapability(rec.id, cap)
        }
    }

    private var indexURL: URL { PluginPaths.root.appendingPathComponent("index.json") }
    private let d = UserDefaults.standard
    static let subsKey = "stv.plugins.subscriptions"
    static let autoRefreshSubsKey = "stv.plugins.autoRefreshSubs"
    static let lastAutoRefreshSubsKey = "stv.plugins.lastAutoRefreshSubsAt"
    private static let autoRefreshInterval: TimeInterval = 6 * 3600
    private var autoRefreshInFlight = false

    @Published var autoRefreshSubscriptions: Bool = true {
        didSet { d.set(autoRefreshSubscriptions, forKey: Self.autoRefreshSubsKey) }
    }

    private init() {
        if d.object(forKey: Self.autoRefreshSubsKey) != nil {
            autoRefreshSubscriptions = d.bool(forKey: Self.autoRefreshSubsKey)
        }
        if let data = try? Data(contentsOf: indexURL), let list = try? JSONDecoder().decode([InstalledPlugin].self, from: data) { plugins = list }
        subscriptions = d.data(forKey: Self.subsKey).flatMap { try? JSONDecoder().decode([PluginSubscription].self, from: $0) } ?? []
        publish()
        #if DEBUG
        DebugPlugins.seedIfRequested(self)
        #endif
    }

    private func publish() {
        Self.snapLock.lock()
        Self.snap = Dictionary(uniqueKeysWithValues: plugins.map { ($0.id, $0) })
        Self.snapLock.unlock()
        revision += 1
    }

    private func save() {
        if let data = try? JSONEncoder().encode(plugins) { try? data.write(to: indexURL, options: .atomic) }
        publish()
    }

    func reloadFromDisk() {
        PluginRuntime.unloadAll()
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([InstalledPlugin].self, from: data) {
            plugins = list
        } else {
            plugins = []
        }
        subscriptions = d.data(forKey: Self.subsKey).flatMap { try? JSONDecoder().decode([PluginSubscription].self, from: $0) } ?? []
        publish()
        ActorRankStore.shared.invalidate()
    }

    func plugin(_ id: String) -> InstalledPlugin? { plugins.first { $0.id == id } }

    /// Installed plugins the current gate lets the user see (adult ones only after the 片源管理 lock is open).
    /// Non-adult plugins always sort before adult plugins while preserving install order within each tier.
    var visiblePlugins: [InstalledPlugin] {
        plugins
            .filter { !$0.manifest.adult || SourceGate.shared.unlocked }
            .sorted {
                if $0.manifest.adult != $1.manifest.adult { return !$0.manifest.adult }
                return $0.installedAt < $1.installedAt
            }
    }

    // MARK: Install / update

    func commit(_ p: PendingInstall) throws {
        let dir = PluginPaths.dir(p.manifest.id)
        try Data(p.source.utf8).write(to: dir.appendingPathComponent(p.manifest.entry), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try JSONEncoder().encode(p.manifest).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
        var rec = p.existing ?? InstalledPlugin(manifest: p.manifest, fileHashes: [:], origin: p.origin)
        rec.manifest = p.manifest
        rec.fileHashes = [p.manifest.entry: p.fileHash]
        rec.publicKey = p.signedBy ?? rec.publicKey
        rec.origin = p.origin
        rec.updatedAt = Date()
        rec.failures = 0
        rec.disabledReason = nil
        rec.cachedCategories = []
        if !p.exported.isEmpty { rec.exported = p.exported }
        if p.existing == nil { rec.enabled = true }
        // Settings removed from the manifest are dropped.
        let keys = Set((p.manifest.settings ?? []).map(\.key))
        rec.settings = rec.settings.filter { keys.contains($0.key) }
        plugins.removeAll { $0.id == rec.id }
        plugins.append(rec)
        save()
        PluginRuntime.unload(rec.id)
        BoardCache.shared.invalidate(pluginID: rec.id)
        Catalog.invalidate(pluginID: rec.id)
        ActorRankStore.shared.invalidate()
        PluginLog.add(rec.id, p.existing == nil ? "安装 \(p.manifest.version)（来源 \(p.origin)）" : "更新到 \(p.manifest.version)")
    }

    func uninstall(_ id: String) {
        guard let rec = plugin(id) else { return }
        PluginRuntime.unload(id)
        PluginSecrets.removeAll(id, keys: (rec.manifest.settings ?? []).map(\.key))
        try? FileManager.default.removeItem(at: PluginPaths.dir(id))
        Task { await PluginCF.removeStore(id) }
        plugins.removeAll { $0.id == id }
        save()
        BoardCache.shared.invalidate(pluginID: id)
        Catalog.invalidate(pluginID: id)
        ActorRankStore.shared.invalidate()
        PluginAccountManager.shared.onPluginRemoved(id)
    }

    func setEnabled(_ id: String, _ on: Bool) {
        mutate(id) { $0.enabled = on; if on { $0.failures = 0; $0.disabledReason = nil } }
        PluginRuntime.unload(id)
        Catalog.invalidate(pluginID: id)
        ActorRankStore.shared.invalidate()
    }

    func setEnabledBatch(_ ids: Set<String>, _ on: Bool) {
        guard !ids.isEmpty else { return }
        var changed = false
        for i in plugins.indices where ids.contains(plugins[i].id) {
            if plugins[i].enabled != on || (on && (plugins[i].failures != 0 || plugins[i].disabledReason != nil)) {
                plugins[i].enabled = on
                if on { plugins[i].failures = 0; plugins[i].disabledReason = nil }
                PluginRuntime.unload(plugins[i].id)
                BoardCache.shared.invalidate(pluginID: plugins[i].id)
                Catalog.invalidate(pluginID: plugins[i].id)
                changed = true
            }
        }
        guard changed else { return }
        save()
        ActorRankStore.shared.invalidate()
    }

    func uninstallBatch(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let targets = plugins.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        for rec in targets {
            PluginRuntime.unload(rec.id)
            PluginSecrets.removeAll(rec.id, keys: (rec.manifest.settings ?? []).map(\.key))
            try? FileManager.default.removeItem(at: PluginPaths.dir(rec.id))
            Task { await PluginCF.removeStore(rec.id) }
            BoardCache.shared.invalidate(pluginID: rec.id)
            Catalog.invalidate(pluginID: rec.id)
            PluginAccountManager.shared.onPluginRemoved(rec.id)
        }
        plugins.removeAll { ids.contains($0.id) }
        save()
        ActorRankStore.shared.invalidate()
    }

    func setSetting(_ id: String, _ key: String, _ value: String) {
        guard let s = plugin(id)?.manifest.settings?.first(where: { $0.key == key }) else { return }
        if s.type == "secret" { PluginSecrets.set(id, key, value) } else { mutate(id) { $0.settings[key] = value } }
        PluginRuntime.unload(id)
    }

    func addDomain(_ id: String, _ domain: String) -> Bool {
        guard let r = DomainRule(domain) else { return false }
        guard plugin(id) != nil else { return false }
        mutate(id) { if !$0.extraDomains.contains(r.text) { $0.extraDomains.append(r.text) } }
        PluginDomainAuthorizer.shared.clearDenials(for: id)
        PluginLog.add(id, "用户授权新域名 \(r.text)")
        PluginRuntime.grantDomainInPlace(id, r.text)
        BoardCache.shared.invalidate(pluginID: id)
        Catalog.invalidate(pluginID: id)
        return true
    }

    func removeDomain(_ id: String, _ domain: String) {
        mutate(id) { $0.extraDomains.removeAll { $0 == domain } }
        PluginDomainAuthorizer.shared.clearDenials(for: id)
        PluginRuntime.unload(id)
    }

    /// 清除数据：cookies, storage, WebKit store (keeps the plugin installed).
    func clearData(_ id: String) {
        PluginRuntime.unload(id)
        let dir = PluginPaths.dir(id)
        for f in ["cookies.plist", "storage.json"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(f)) }
        mutate(id) { $0.learnedUA = nil; $0.cachedCategories = [] }
        BoardCache.shared.invalidate(pluginID: id)
        Catalog.invalidate(pluginID: id)
        ActorRankStore.shared.invalidate()
        Task { await PluginCF.removeStore(id) }
        PluginAccountManager.shared.onPluginDataCleared(id)
        PluginLog.add(id, "已清除 cookie / 存储 / 浏览器数据")
    }

    func setLearnedUA(_ id: String, _ ua: String) {
        let trimmed = ua.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutate(id) { $0.learnedUA = trimmed }
        PluginRuntime.setLearnedUAInPlace(id, trimmed)
    }

    func cacheCategories(_ id: String, _ cats: [PluginCategory]) {
        guard plugin(id)?.cachedCategories != cats else { return }
        mutate(id) { $0.cachedCategories = cats }
    }

    func recordExports(_ id: String, _ exp: [String]) {
        guard plugin(id)?.exported != exp else { return }
        mutate(id) { $0.exported = exp }
    }

    /// Watchdog: 3 consecutive timeouts / memory blow-ups → disable.
    func recordOutcome(_ id: String, error: PluginError?) {
        guard let rec = plugin(id) else { return }
        // Only script execution timeouts / memory blow-ups count toward auto-disable;
        // network timeouts from a slow site (E_NETWORK) never disable a plugin.
        let scriptTimeout: Bool = {
            guard case .runtime(let code, let message)? = error else { return false }
            return code == "E_TIMEOUT" && message.contains("执行超时")
        }()
        if let e = error, e.code == "E_MEMORY" || scriptTimeout {
            let n = rec.failures + 1
            mutate(id) {
                $0.failures = n
                if n >= 3 { $0.enabled = false; $0.disabledReason = "连续 \(n) 次超时或内存超限，已自动停用" }
            }
            if n >= 3 { PluginRuntime.unload(id); PluginLog.add(id, "⛔︎ 连续 \(n) 次超时/内存超限，已自动停用") }
        } else if rec.failures != 0 {
            mutate(id) { $0.failures = 0 }
        }
    }

    func importWebCookies(_ id: String) async {
        guard let rec = plugin(id) else { return }
        let domains = rec.manifest.httpDomains + rec.extraDomains
        let store = PluginCF.configuration(id).websiteDataStore
        let cookies = PluginCF.filterAllowedCookies(await store.httpCookieStore.allCookies(), domains: domains)
        PluginRuntime.jar(id).add(cookies)
        PluginVerifyHost.shared.clearCooldown(for: id)
        PluginLog.add(id, "从验证页同步 \(cookies.count) 个 cookie")
    }

    /// Parses raw `k1=v1; k2=v2` header text or Cookie-Editor JSON array and injects into the plugin's
    /// isolated cookie jar across all authorized HTTP domains so native phone/QR/manual logins work seamlessly.
    @discardableResult
    func importManualCookies(_ id: String, rawCookie: String) -> Int {
        guard let rec = plugin(id) else { return 0 }
        let trimmed = rawCookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        let expires = Date().addingTimeInterval(365 * 24 * 3600)
        var targetDomains: [String] = []
        var seenDomains = Set<String>()
        func addDomain(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .replacingOccurrences(of: "*.", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !clean.isEmpty else { return }
            if seenDomains.insert(clean).inserted { targetDomains.append(clean) }
            let parts = clean.split(separator: ".").map(String.init)
            if parts.count >= 3 {
                let last2 = "\(parts[parts.count - 2]).\(parts[parts.count - 1])"
                let parent = (["com.cn", "net.cn", "org.cn", "co.jp", "co.kr", "co.uk"].contains(last2) && parts.count >= 4)
                    ? "\(parts[parts.count - 3]).\(last2)"
                    : last2
                let dotParent = ".\(parent)"
                if seenDomains.insert(dotParent).inserted { targetDomains.append(dotParent) }
            }
        }
        if let lu = rec.manifest.loginUrl, let host = URL(string: lu)?.host { addDomain(host) }
        for d in rec.manifest.httpDomains + rec.extraDomains { addDomain(d) }
        for rule in rec.manifest.cookieShareRules {
            addDomain(rule.from)
            for t in rule.to { addDomain(t) }
        }
        guard !targetDomains.isEmpty else { return 0 }

        var built: [HTTPCookie] = []
        if trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for item in arr {
                let name = (item["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let value = (item["value"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let itemDomain = (item["domain"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let domainsToWrite = itemDomain.isEmpty ? targetDomains : [itemDomain] + targetDomains
                let path = (item["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "/"
                for dom in Set(domainsToWrite) {
                    if let c = HTTPCookie(properties: [
                        .name: name, .value: value, .domain: dom, .path: path, .expires: expires,
                    ]) { built.append(c) }
                }
            }
        } else {
            let normalized = trimmed
                .replacingOccurrences(of: "\r\n", with: ";")
                .replacingOccurrences(of: "\n", with: ";")
            var pairs: [(String, String)] = []
            for seg in normalized.split(separator: ";") {
                let s = seg.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let eq = s.firstIndex(of: "=") else { continue }
                let k = String(s[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
                let v = String(s[s.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !k.isEmpty else { continue }
                let lk = k.lowercased()
                if ["path", "domain", "expires", "max-age", "samesite", "secure", "httponly"].contains(lk) { continue }
                pairs.append((k, v))
            }
            for (k, v) in pairs {
                for dom in targetDomains {
                    if let c = HTTPCookie(properties: [
                        .name: k, .value: v, .domain: dom, .path: "/", .expires: expires,
                    ]) { built.append(c) }
                }
            }
        }
        guard !built.isEmpty else { return 0 }
        PluginRuntime.jar(id).add(built)
        PluginLog.add(id, "已导入 \(built.count) 条登录 Cookie（覆盖 \(targetDomains.count) 个授权域）")
        return built.count
    }

    private func mutate(_ id: String, _ f: (inout InstalledPlugin) -> Void) {
        guard let i = plugins.firstIndex(where: { $0.id == id }) else { return }
        f(&plugins[i])
        save()
    }

    // MARK: Subscriptions

    func addSubscription(_ url: String) async throws {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: u)?.scheme == "https" || URL(string: u)?.scheme == "http" else { throw PluginError.install("订阅地址必须是 http(s) 链接") }
        var sub = PluginSubscription(url: u)
        try await refresh(&sub)
        subscriptions.removeAll { $0.url == u }
        subscriptions.append(sub)
        saveSubs()
    }

    func refreshSubscriptions() async {
        let current = subscriptions
        guard !current.isEmpty else { return }
        var results: [String: PluginSubscription] = [:]
        await withTaskGroup(of: PluginSubscription.self) { tg in
            var iter = current.makeIterator()
            func enqueueNext() -> Bool {
                guard var s = iter.next() else { return false }
                tg.addTask {
                    do {
                        let data = try await PluginInstaller.download(s.url, limit: 1 << 20)
                        try PluginInstaller.applySubscription(data, to: &s)
                    } catch {
                        s.error = error.localizedDescription
                    }
                    return s
                }
                return true
            }
            for _ in 0..<6 { if !enqueueNext() { break } }
            for await updated in tg {
                results[updated.url] = updated
                _ = enqueueNext()
            }
        }
        for i in subscriptions.indices {
            if let u = results[subscriptions[i].url] { subscriptions[i] = u }
        }
        d.set(Date().timeIntervalSince1970, forKey: Self.lastAutoRefreshSubsKey)
        saveSubs()
    }

    /// Silently refreshes all plugin subscriptions on app launch / foreground when auto-refresh is enabled
    /// and at least `autoRefreshInterval` (6h) has elapsed since the previous refresh.
    func autoRefreshSubscriptionsIfNeeded() async {
        guard autoRefreshSubscriptions, !subscriptions.isEmpty, !autoRefreshInFlight else { return }
        let now = Date().timeIntervalSince1970
        let last = d.double(forKey: Self.lastAutoRefreshSubsKey)
        if last > 0, now - last < Self.autoRefreshInterval { return }
        autoRefreshInFlight = true
        defer { autoRefreshInFlight = false }
        await refreshSubscriptions()
    }

    func refreshSubscription(_ url: String) async {
        guard let idx = subscriptions.firstIndex(where: { $0.url == url }) else { return }
        var s = subscriptions[idx]
        do { try await refresh(&s) } catch { s.error = error.localizedDescription }
        if let currentIdx = subscriptions.firstIndex(where: { $0.url == url }) {
            subscriptions[currentIdx] = s
            saveSubs()
        }
    }

    func removeFailedSubscriptions() -> Int {
        let before = subscriptions.count
        subscriptions.removeAll { $0.error != nil }
        let removed = before - subscriptions.count
        if removed > 0 { saveSubs() }
        return removed
    }

    func removeSubscription(_ url: String) { subscriptions.removeAll { $0.url == url }; saveSubs() }

    private func refresh(_ sub: inout PluginSubscription) async throws {
        let data = try await PluginInstaller.download(sub.url, limit: 1 << 20)
        try PluginInstaller.applySubscription(data, to: &sub)
    }

    private func saveSubs() {
        if let data = try? JSONEncoder().encode(subscriptions) { d.set(data, forKey: Self.subsKey) }
        revision += 1
    }

    // MARK: Updates

    /// Pending updates (newer version at `update.url`), checked concurrently (up to 6 at a time).
    func checkUpdates() async -> [PendingInstall] {
        let candidates: [(id: String, url: String, version: String, origin: String)] = plugins.compactMap { p in
            guard let u = p.manifest.update?.url, !u.isEmpty else { return nil }
            return (p.id, u, p.manifest.version, p.origin)
        }
        guard !candidates.isEmpty else { return [] }
        var byIndex: [Int: PendingInstall] = [:]
        await withTaskGroup(of: (Int, PendingInstall?).self) { tg in
            var next = 0
            func enqueue() -> Bool {
                guard next < candidates.count else { return false }
                let idx = next
                let item = candidates[idx]
                next += 1
                tg.addTask {
                    do {
                        let pending = try await PluginInstaller.prepare(manifestURL: item.url, origin: item.origin)
                        if PluginManifest.compare(pending.manifest.version, item.version) > 0 {
                            return (idx, pending)
                        }
                    } catch {
                        PluginLog.add(item.id, "检查更新失败：\(error.localizedDescription)")
                    }
                    return (idx, nil)
                }
                return true
            }
            for _ in 0..<6 { if !enqueue() { break } }
            for await (idx, pending) in tg {
                if let pending { byIndex[idx] = pending }
                _ = enqueue()
            }
        }
        return byIndex.keys.sorted().compactMap { byIndex[$0] }
    }
}

/// Download / parse / validate a plugin before the user confirms. Nothing here touches installed state.
enum PluginInstaller {
    private final class NoRedirects:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
        func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void){completionHandler(nil)}
    }
    static let allowInsecureKey = "stv.plugins.allowInsecureURLs"
    /// Opt-in for self-hosted reverse proxies: http, custom ports, credentials, IP literals and LAN hosts.
    static var allowInsecureURLs: Bool {
        get { UserDefaults.standard.bool(forKey: allowInsecureKey) }
        set { UserDefaults.standard.set(newValue, forKey: allowInsecureKey) }
    }
    static func checkedDownloadURL(_ value:String) throws -> URL {
        guard let url=URL(string:value), let scheme=url.scheme?.lowercased(), scheme=="https" || scheme=="http", let host=url.host, !host.isEmpty else {
            throw PluginError.install("插件/订阅地址无效")
        }
        if !allowInsecureURLs {
            guard url.scheme=="https", url.user==nil, url.password==nil, url.port==nil || url.port==443, !NetGuard.isIPLiteral(host) else {
                throw PluginError.install("插件/订阅地址只支持无凭证的 HTTPS 公网域名和443端口")
            }
        }
        return url
    }
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.timeoutIntervalForRequest = 10
        c.timeoutIntervalForResource = 15
        return URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func download(_ url: String, limit: Int) async throws -> Data {
        var next=url
        for hop in 0...5 {
            let u=try checkedDownloadURL(next)
            var req=URLRequest(url:u)
            req.setValue("STV/\(AppInfo.version) plugin-installer",forHTTPHeaderField:"User-Agent")
            let data:Data;let response:HTTPURLResponse
            #if DEBUG
            let fixture=PluginFixtures.responder?(req)
            #else
            let fixture:PluginFixtures.Reply?=nil
            #endif
            if let fixture {
                data=fixture.body
                response=HTTPURLResponse(url:u,statusCode:fixture.status,httpVersion:nil,headerFields:fixture.headers)!
            } else {
                if !allowInsecureURLs {
                    if await Task.detached(operation:{NetGuard.resolvesToBlocked(u.host!)}).value { throw PluginError.install("插件/订阅地址解析到本机或内网，已拒绝") }
                }
                let (body,resp)=try await session.data(for:req)
                guard let http=resp as? HTTPURLResponse else { throw PluginError.install("插件下载响应无效") }
                data=body;response=http
            }
            if [301,302,303,307,308].contains(response.statusCode),let location=response.value(forHTTPHeaderField:"Location") {
                guard hop<5,let target=URL(string:location,relativeTo:u)?.absoluteURL else { throw PluginError.install("插件跳转过多或地址无效") }
                next=target.absoluteString;continue
            }
            guard (200..<300).contains(response.statusCode) else { throw PluginError.install("下载失败 HTTP \(response.statusCode)：\(u.host ?? "")") }
            guard data.count<=limit else { throw PluginError.install("文件太大（>\(limit/1024)KB）") }
            return data
        }
        throw PluginError.install("插件跳转过多")
    }

    /// Text pasted / scanned by the user: a manifest URL, a subscription URL, an M3U URL, a bundle JSON or an M3U list.
    enum Pasted { case plugin(PendingInstall), subscription(String) }
    static func interpret(_ text: String) async throws -> Pasted {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if M3UImport.isChannelList(t) { return .plugin(try prepareM3U(t, url: nil, name: nil, origin: "粘贴")) }
        if t.hasPrefix("http://") || t.hasPrefix("https://") {
            let data = try await download(t, limit: 2 << 20)
            if let list = String(data: data, encoding: .utf8), M3UImport.isChannelList(list) {
                return .plugin(try prepareM3U(list, url: t, name: nil, origin: t))
            }
            if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if o["plugins"] != nil { return .subscription(t) }
                if o["manifest"] != nil { return .plugin(try prepare(bundle: data, origin: t)) }
                if o["schema"] != nil { return .plugin(try await prepare(manifestData: data, manifestURL: t, origin: t)) }
            }
            throw PluginError.install("这个链接不是插件 manifest / .idjplugin / 订阅列表 / M3U")
        }
        guard let data = t.data(using: .utf8) else { throw PluginError.install("无法识别") }
        return .plugin(try prepare(bundle: data, origin: "粘贴"))
    }

    /// A reviewed M3U channel list becomes a static video plugin, under the same rules as scripts/source-compat/m3u_to_idj.py.
    static func prepareM3U(_ text: String, url: String?, name: String?, origin: String) throws -> PendingInstall {
        let channels: [M3UImport.Channel]
        do { channels = try M3UImport.parse(text, base: url) }
        catch let e as M3UImport.Rejected { throw PluginError.install("M3U 导入失败：" + e.message) }
        let given = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = !given.isEmpty ? given : (url.flatMap { M3UImport.name(fromURL: $0) } ?? "M3U 频道列表")
        let data = try M3UImport.bundle(channels, name: title, id: M3UImport.importID(url ?? text), author: "M3U 导入")
        return try prepare(bundle: data, origin: origin)
    }

    static func prepare(manifestURL: String, origin: String) async throws -> PendingInstall {
        let data = try await download(manifestURL, limit: 2 << 20)
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["manifest"] != nil {
            return try prepare(bundle: data, origin: origin)
        }
        return try await prepare(manifestData: data, manifestURL: manifestURL, origin: origin)
    }

    static func prepare(manifestData: Data, manifestURL: String, origin: String) async throws -> PendingInstall {
        let m = try PluginManifest.decode(manifestData)
        guard let base = URL(string: manifestURL), let entry = URL(string: m.entry, relativeTo: base) else { throw PluginError.install("entry 地址无效") }
        let js = try await download(entry.absoluteString, limit: 2 << 20)
        return try validate(manifest: m, source: js, origin: origin)
    }

    static func prepare(bundle data: Data, origin: String) throws -> PendingInstall {
        let b: PluginBundle
        do { b = try JSONDecoder().decode(PluginBundle.self, from: data) }
        catch {
            if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let m = o["manifest"] {
                _ = try PluginManifest.decode(try JSONSerialization.data(withJSONObject: m))
            }
            throw PluginError.install("不是合法的 .idjplugin（需要 {\"manifest\":…, \"files\":{…}}）")
        }
        let raw = try JSONSerialization.data(withJSONObject: (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["manifest"] ?? [:])
        let m = try PluginManifest.decode(raw)
        guard let js = b.files[m.entry] else { throw PluginError.install("包里缺少入口文件 \(m.entry)") }
        if b.files.count > 1 { throw PluginError.install("idj1 插件只能有一个脚本文件（不支持 import）") }
        return try validate(manifest: m, source: Data(js.utf8), origin: origin)
    }

    struct LocalFilePayload {
        let name: String
        let result: Result<Data, Error>
    }

    enum LocalFileBatchOutcome {
        case backup(Data)
        case single(PendingInstall)
        case batch(items: [PendingInstall], failed: [String])
        case failed([String])
    }

    /// Prepares one or more locally selected files (`.idjplugin`, `.m3u`, or a single app backup file).
    /// Multi-selection isolates per-file errors, rejects mixed backup files safely, and deduplicates by plugin ID.
    static func prepareLocalFiles(_ files: [LocalFilePayload]) -> LocalFileBatchOutcome {
        guard !files.isEmpty else { return .failed(["未选择任何文件"]) }
        if files.count == 1 {
            let f = files[0]
            switch f.result {
            case .failure(let err):
                if (err as? CocoaError)?.code == .fileReadTooLarge {
                    return .failed(["文件过大（超过 64 MB）"])
                }
                return .failed([err.localizedDescription])
            case .success(let d):
                if AppBackup.isBackupData(d) { return .backup(d) }
                do {
                    if let list = String(data: d, encoding: .utf8), M3UImport.isChannelList(list) {
                        let baseName = (f.name as NSString).deletingPathExtension
                        return .single(try prepareM3U(list, url: nil, name: baseName, origin: "文件：" + f.name))
                    }
                    return .single(try prepare(bundle: d, origin: "文件：" + f.name))
                } catch {
                    return .failed([error.localizedDescription])
                }
            }
        }

        var prepared: [PendingInstall] = []
        var seenIndexByID: [String: Int] = [:]
        var failures: [String] = []

        for f in files {
            let d: Data
            switch f.result {
            case .failure(let err):
                let reason = (err as? CocoaError)?.code == .fileReadTooLarge ? "文件过大（超过 64 MB）" : err.localizedDescription
                failures.append("\(f.name)：\(reason)")
                continue
            case .success(let loaded):
                d = loaded
            }

            if AppBackup.isBackupData(d) {
                failures.append("\(f.name)：备份文件请单独导入")
                continue
            }

            do {
                let p: PendingInstall
                if let list = String(data: d, encoding: .utf8), M3UImport.isChannelList(list) {
                    let baseName = (f.name as NSString).deletingPathExtension
                    p = try prepareM3U(list, url: nil, name: baseName, origin: "文件：" + f.name)
                } else {
                    p = try prepare(bundle: d, origin: "文件：" + f.name)
                }

                if let existingIdx = seenIndexByID[p.manifest.id] {
                    let prev = prepared[existingIdx]
                    if PluginManifest.compare(p.manifest.version, prev.manifest.version) > 0 {
                        prepared[existingIdx] = p
                        failures.append("\(prev.origin)：同批次存在更新版本 v\(p.manifest.version)，已替换")
                    } else {
                        failures.append("\(f.name)：与同批次插件「\(p.manifest.name)」重复，已跳过")
                    }
                } else {
                    seenIndexByID[p.manifest.id] = prepared.count
                    prepared.append(p)
                }
            } catch {
                failures.append("\(f.name)：\(error.localizedDescription)")
            }
        }

        if prepared.isEmpty { return .failed(failures) }
        if prepared.count == 1 && failures.isEmpty { return .single(prepared[0]) }
        return .batch(items: prepared, failed: failures)
    }

    @MainActor static func validateOnMain(manifest m: PluginManifest, source: Data, origin: String) throws -> PendingInstall {
        try validate(manifest: m, source: source, origin: origin)
    }

    static func validate(manifest m: PluginManifest, source: Data, origin: String) throws -> PendingInstall {
        let problems = m.problems()
        guard problems.isEmpty else { throw PluginError.invalidManifest(problems) }
        guard let text = String(data: source, encoding: .utf8) else { throw PluginError.install("脚本不是 UTF-8 文本") }
        let hash = PluginManifest.fileHash(source)
        let existing = PluginStore.snapshot(m.id)
        let signer: String? = m.integrity?.signature?.publicKey
        if let e = existing, PluginManifest.compare(m.version, e.manifest.version) < 0 {
            throw PluginError.install("版本 \(m.version) 比已安装的 \(e.manifest.version) 旧")
        }
        // Compile check in a throw-away sandbox with no network (top-level code cannot phone home).
        let exported = try PluginRuntime.syntaxCheck(manifest: m, source: text)
        for c in m.type.requiredCapabilities where !exported.contains(c) { throw PluginError.install("脚本没有实现 \(c)()") }
        return PendingInstall(manifest: m, source: text, fileHash: hash, origin: origin, existing: existing,
                              diff: existing.map { PermissionDiff(old: $0.manifest, new: m) }, signedBy: signer, exported: exported.sorted())
    }

    static func applySubscription(_ data: Data, to sub: inout PluginSubscription) throws {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw PluginError.install("订阅不是 JSON 对象") }
        // Reject foreign formats before mutating a saved subscription.
        if o["sites"] != nil || o["spider"] != nil || o["lives"] != nil {
            throw PluginError.install("不支持 TVBox 配置格式，请使用 idj1 插件订阅")
        }
        guard o["plugins"] is [Any] else {
            throw PluginError.install("不是 idj1 订阅（需要 plugins 数组）；阅读 RSS 规则不能直接导入")
        }
        sub.name = o["name"] as? String ?? URL(string: sub.url)?.host ?? "订阅"
        let entries = (o["plugins"] as? [[String: Any]] ?? []).compactMap { e -> PluginSubscription.Entry? in
            guard let id = e["id"] as? String, let m = e["manifest"] as? String, let base = URL(string: sub.url),
                  let abs = URL(string: m, relativeTo: base)?.absoluteString else { return nil }
            return .init(id: id, name: e["name"] as? String ?? id, manifest: abs, type: e["type"] as? String, adult: e["adult"] as? Bool,
                         version: e["version"] as? String, description: e["description"] as? String)
        }
        sub.plugins = entries
        sub.fetchedAt = Date()
        sub.error = nil
    }

    /// Plugins shipped inside the app (Resources/Plugins/*.idjplugin) — offered under 推荐插件, never auto-installed.
    static func bundled() -> [(name: String, manifest: PluginManifest, data: Data)] {
        guard let root = Bundle.main.resourceURL else { return [] }
        // xcodegen flattens resource groups, so look both in the bundle root and in a Plugins folder.
        let files = [root, root.appendingPathComponent("Plugins")].flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
        return files.filter { $0.pathExtension == "idjplugin" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { f in
            guard let d = try? Data(contentsOf: f),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let mo = o["manifest"],
                  let md = try? JSONSerialization.data(withJSONObject: mo), let m = try? PluginManifest.decode(md) else { return nil }
            return (f.deletingPathExtension().lastPathComponent, m, d)
        }
    }
}

/// Loaded plugin instances (lazy, one per enabled plugin).
enum PluginRuntime {
    nonisolated(unsafe) private static var instances: [String: PluginInstance] = [:]
    nonisolated(unsafe) private static var jars: [String: PluginCookieJar] = [:]
    private static let lock = NSLock()

    static func unload(_ id: String) {
        lock.lock(); let i = instances.removeValue(forKey: id); jars[id] = nil; lock.unlock()
        i?.shutdown()
    }

    static func grantDomainInPlace(_ id: String, _ ruleText: String) {
        lock.withLock { instances[id]?.host.addExtraDomain(ruleText) }
    }

    static func setLearnedUAInPlace(_ id: String, _ ua: String) {
        lock.withLock { instances[id]?.host.learnedUA = ua }
    }

    static func unloadAll() {
        let all: [PluginInstance] = lock.withLock {
            let v = Array(instances.values)
            instances.removeAll()
            jars.removeAll()
            return v
        }
        for i in all { i.shutdown() }
    }

    static func jar(_ id: String) -> PluginCookieJar {
        lock.lock(); defer { lock.unlock() }
        if let i = instances[id] { return i.host.net.jar }
        if let j = jars[id] { return j }
        let persist = PluginStore.snapshot(id)?.manifest.allowsLogin ?? false
        let j = PluginCookieJar(file: PluginPaths.dir(id).appendingPathComponent("cookies.plist"), persistSessionCookies: persist)
        jars[id] = j
        return j
    }

    static func clearCookies(_ id: String) {
        jar(id).clear()
        try? FileManager.default.removeItem(at: PluginPaths.dir(id).appendingPathComponent("cookies.plist"))
    }

    private static func cached(_ id: String) -> PluginInstance? { lock.withLock { instances[id] } }
    /// Stores `inst` unless another load won the race (returns the winner then).
    private static func store(_ id: String, _ inst: PluginInstance) -> PluginInstance? {
        lock.withLock {
            if let existing = instances[id] { return existing }
            instances[id] = inst
            jars[id] = nil
            return nil
        }
    }

    static func instance(_ id: String) async throws -> PluginInstance {
        if let i = cached(id) { return i }
        guard let rec = PluginStore.snapshot(id) else { throw PluginError.runtime(code: "E_NOT_FOUND", message: "插件未安装：\(id)") }
        guard rec.enabled else { throw PluginError.runtime(code: "E_UNSUPPORTED", message: "插件已停用" + (rec.disabledReason.map { "：\($0)" } ?? "")) }
        let dir = PluginPaths.dir(id)
        let file = dir.appendingPathComponent(rec.manifest.entry)
        guard let data = try? Data(contentsOf: file) else { throw PluginError.integrity("脚本文件缺失") }
        var settings = rec.settings
        for s in rec.manifest.settings ?? [] where s.type == "secret" { settings[s.key] = nil }
        let inst = try await Task.detached(priority: .userInitiated) {
            try PluginInstance(manifest: rec.manifest, source: String(decoding: data, as: UTF8.self), dir: dir, settings: settings,
                               extraDomains: rec.extraDomains, learnedUA: rec.learnedUA)
        }.value
        if let existing = store(id, inst) { inst.shutdown(); return existing }
        let exp = inst.exported.sorted()
        if rec.exported != exp {
            await MainActor.run { PluginStore.shared.recordExports(id, exp) }
        }
        if inst.exported.contains("init") { _ = try? await inst.call("init", [:]) }
        return inst
    }

    nonisolated static func supportsCapability(_ id: String, _ cap: String) -> Bool {
        if let rec = PluginStore.snapshot(id) {
            if rec.manifest.capabilities.contains(cap) { return true }
            if rec.exported?.contains(cap) == true { return true }
        }
        return cached(id)?.exported.contains(cap) == true
    }

    nonisolated static func supportsDanmaku(_ id: String) -> Bool {
        supportsCapability(id, "danmaku")
    }

    /// Calls a plugin function with optional watchdog bookkeeping and custom script timeout.
    static func call(_ id: String, _ fn: String, _ arg: [String: Any], timeout: Double = 10, countWatchdog: Bool = true) async throws -> Any {
        let inst = try await instance(id)
        do {
            let r = try await inst.call(fn, arg, timeout: timeout)
            if countWatchdog { await MainActor.run { PluginStore.shared.recordOutcome(id, error: nil) } }
            return r
        } catch let e as PluginError {
            PluginLog.add(id, "✕ \(fn)() \(e.code) \(e.errorDescription ?? "")")
            if countWatchdog { await MainActor.run { PluginStore.shared.recordOutcome(id, error: e) } }
            throw e
        }
    }

    /// Compiles + loads the script with network disabled; returns exported function names.
    static func syntaxCheck(manifest: PluginManifest, source: String) throws -> Set<String> {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-check-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var m = manifest
        m.permissions.http = ["offline.invalid"]
        m.permissions.media = []
        m.permissions.cloudflare = false
        let inst = try PluginInstance(manifest: m, source: source, dir: tmp, settings: [:], extraDomains: [], learnedUA: nil)
        defer { inst.shutdown() }
        return inst.exported
    }
}
