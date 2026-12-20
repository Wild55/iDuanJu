import XCTest
import UIKit
@testable import STV

/// 1.5 plugin runtime: sandbox isolation, host API, manifest validation, bundled comic plugins (offline fixtures),
/// JM stripe unscramble, 苹果 CMS parsing and the minors content filter.
final class PluginTests: XCTestCase {

    // MARK: helpers

    static func manifest(id: String = "com.test.sandbox", http: [String] = ["example.com", "*.example.com"], storage: Bool = false,
                         type: String = "comic", caps: [String] = ["detail", "pages"], extra: [String: Any] = [:]) -> PluginManifest {
        var o: [String: Any] = ["schema": 1, "id": id, "name": "T", "version": "1.0.0", "author": ["name": "t"], "type": type, "adult": false,
                                "minAppVersion": "1.5", "entry": "main.js", "permissions": ["http": http, "storage": storage], "capabilities": caps]
        for (k, v) in extra { o[k] = v }
        return try! PluginManifest.decode(try! JSONSerialization.data(withJSONObject: o))
    }

    static let stub = "export default { async detail(){ return {} }, async pages(){ return {images:[]} } };"

    func instance(_ src: String = PluginTests.stub, manifest m: PluginManifest = PluginTests.manifest()) throws -> PluginInstance {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try PluginInstance(manifest: m, source: src, dir: dir, settings: [:], extraDomains: [], learnedUA: nil)
    }

    func code(_ e: Error) -> String {
        if case let PluginError.runtime(code, _) = e { return code }
        return "\(e)"
    }

    func expectCode(_ want: String, _ body: () async throws -> Any, file: StaticString = #filePath, line: UInt = #line) async {
        do { let v = try await body(); XCTFail("expected \(want), got \(v)", file: file, line: line) }
        catch { XCTAssertEqual(code(error), want, "\(error)", file: file, line: line) }
    }

    static func fixture(_ path: String) -> Data {
        (try? Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/Plugins/" + path))) ?? Data()
    }

    /// Longest-prefix URL → fixture file responder.
    static func responder(_ map: [String: String]) -> (URLRequest) -> PluginFixtures.Reply? {
        { req in
            let u = req.url?.absoluteString ?? ""
            guard let k = map.keys.filter({ u.hasPrefix($0) }).max(by: { $0.count < $1.count }) else { return PluginFixtures.Reply(status: 404, body: Data()) }
            return PluginFixtures.Reply(status: 200, headers: ["content-type": "text/html; charset=utf-8"], body: fixture(map[k]!))
        }
    }

    override func tearDown() {
        PluginFixtures.responder = nil
        PluginNet.testProtocolClasses = nil
        NetGuard.resolverOverride = nil
        PluginDomainAuthorizer.resetForTesting()
        PluginVerifyHost.resetForTesting()
        super.tearDown()
    }

    // MARK: sandbox isolation

    func testEvalAndFunctionConstructorsAreBlocked() async throws {
        let p = try instance()
        defer { p.shutdown() }
        for src in ["eval('1+1')", "new Function('return 1')()", "Function('return 1')()",
                    "(async function(){}).constructor('return 1')()", "(function*(){}).constructor('yield 1')().next()"] {
            do { _ = try await p.evalForTest(src); XCTFail("\(src) should throw") }
            catch { XCTAssertTrue("\(error)".lowercased().contains("eval") || "\(error)".contains("not supported") || code(error) != "", "\(src): \(error)") }
        }
        let leaked = try await p.evalForTest("typeof __host + ',' + typeof require + ',' + typeof fetch + ',' + typeof XMLHttpRequest + ',' + typeof std + ',' + typeof os")
        XCTAssertEqual(leaked as? String, "undefined,undefined,undefined,undefined,undefined,undefined")
        let frozen = try await p.evalForTest("(() => { try { host.http.request = 1 } catch(e) {} ; return Object.isFrozen(host) && Object.isFrozen(host.http) })()")
        XCTAssertEqual(frozen as? Bool, true)
    }

    func testImportIsRejected() throws {
        XCTAssertThrowsError(try instance("import x from './lib.js'; export default { detail(){}, pages(){} };"))
        XCTAssertThrowsError(try instance("export default 42;"))
    }

    func testInfiniteLoopTimesOut() async throws {
        let p = try instance("export default { detail(){}, pages(){}, async home(){ for(;;){} } };")
        defer { p.shutdown() }
        let t = Date()
        await expectCode("E_TIMEOUT") { try await p.call("home", [:], timeout: 1) }
        XCTAssertLessThan(Date().timeIntervalSince(t), 5)
        // The instance stays usable after an interrupt.
        let ok = try await p.evalForTest("1+2")
        XCTAssertEqual(ok as? Int, 3)
    }

    func testMemoryCap() async throws {
        let p = try instance("export default { detail(){}, pages(){}, async home(){ const a=[]; for(;;) a.push('x'.repeat(1<<20) + a.length) } };")
        defer { p.shutdown() }
        await expectCode("E_MEMORY") { try await p.call("home", [:], timeout: 20) }
    }

    func testHttpAllowListAndAddressGuards() async throws {
        PluginFixtures.responder = { _ in PluginFixtures.Reply(body: Data("ok".utf8)) }
        let p = try instance()
        defer { p.shutdown() }
        let ok = try await p.evalForTest("(async () => (await host.http.get('https://www.example.com/a')).body)()")
        XCTAssertEqual(ok as? String, "ok")
        for u in ["https://evil.test/", "https://127.0.0.1/", "https://[::1]/", "http://example.com:8080/", "file:///etc/passwd", "ftp://example.com/"] {
            do { _ = try await p.evalForTest("(async () => (await host.http.get('\(u)')).status)()"); XCTFail("\(u) should be blocked") }
            catch { XCTAssertEqual(code(error), "E_PERMISSION", "\(u): \(error)") }
        }
        let allowed = try await p.evalForTest("[host.http.allowed('https://example.com/'), host.http.allowed('https://example.com.evil.test/'), host.http.allowed('https://10.0.0.1/')]")
        XCTAssertEqual(allowed as? [Bool], [true, false, false])
    }

    func testPrivateDNSAndLoopbackResolutionBlocked() async throws {
        NetGuard.resolverOverride = { h in h.hasPrefix("lan.") ? ["192.168.1.10"] : h.hasPrefix("lo.") ? ["127.0.0.1"] : h.hasPrefix("v6.") ? ["fd00::1"] : ["93.184.216.34"] }
        for ip in ["10.1.2.3", "172.16.0.1", "192.168.0.1", "127.0.0.1", "169.254.1.1", "100.64.0.1", "::1", "fe80::1", "fd12::1", "0.0.0.0"] {
            XCTAssertTrue(NetGuard.isBlockedIP(ip), ip)
        }
        XCTAssertFalse(NetGuard.isBlockedIP("93.184.216.34"))
        XCTAssertFalse(NetGuard.isBlockedIP("198.18.0.5"), "Clash fake-ip range must stay usable")
        let p = try instance()
        defer { p.shutdown() }
        for h in ["lan.example.com", "lo.example.com", "v6.example.com"] {
            do { _ = try await p.evalForTest("(async () => (await host.http.get('https://\(h)/')).status)()"); XCTFail(h) }
            catch { XCTAssertEqual(code(error), "E_PERMISSION", "\(h): \(error)") }
        }
    }

    final class RedirectStub: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let u = request.url!
            if u.host == "a.example.com" {
                let to = URL(string: u.path == "/ok" ? "https://b.example.com/final" : "https://evil.test/steal")!
                let r = HTTPURLResponse(url: u, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": to.absoluteString, "Set-Cookie": "sid=1; Path=/"])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: to), redirectResponse: r)
                return
            }
            let r = HTTPURLResponse(url: u, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("final".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    func testRedirectToUnlistedHostIsBlocked() async throws {
        PluginNet.testProtocolClasses = [RedirectStub.self]
        NetGuard.resolverOverride = { _ in ["93.184.216.34"] }
        let p = try instance()
        defer { p.shutdown() }
        let ok = try await p.evalForTest("(async () => { const r = await host.http.get('https://a.example.com/ok'); return r.body + '@' + r.url })()")
        XCTAssertEqual(ok as? String, "final@https://b.example.com/final")
        await expectCode("E_PERMISSION") { try await p.evalForTest("(async () => (await host.http.get('https://a.example.com/bad')).body)()") }
    }

    func testForbiddenHeadersAndPerPluginCookies() async throws {
        var seen: [URLRequest] = []
        PluginFixtures.responder = { r in
            guard let h = r.url?.host, h == "example.com" || h.hasSuffix(".example.com") else { return nil }
            seen.append(r); return PluginFixtures.Reply(body: Data("x".utf8))
        }
        let a = try instance(manifest: Self.manifest(id: "com.test.a"))
        let b = try instance(manifest: Self.manifest(id: "com.test.b"))
        defer { a.shutdown(); b.shutdown() }
        a.host.net.jar.add([HTTPCookie(properties: [.domain: "example.com", .path: "/", .name: "sid", .value: "A", .secure: "TRUE"])!])
        _ = try await a.evalForTest("(async () => (await host.http.get('https://example.com/', { headers: { Cookie: 'sid=forged', Host: 'evil.test', Referer: 'https://example.com/' } })).status)()")
        _ = try await b.evalForTest("(async () => (await host.http.get('https://example.com/')).status)()")
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen[0].value(forHTTPHeaderField: "Cookie"), "sid=A", "own jar only, forged Cookie header dropped")
        XCTAssertNotEqual(seen[0].value(forHTTPHeaderField: "Host"), "evil.test")
        XCTAssertEqual(seen[0].value(forHTTPHeaderField: "Referer"), "https://example.com/")
        XCTAssertNil(seen[1].value(forHTTPHeaderField: "Cookie"), "plugin B must not see plugin A's cookies")
        XCTAssertFalse((HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == "sid" && $0.value == "A" })
    }

    func testStorageNeedsPermissionAndIsPerPlugin() async throws {
        let none = try instance()
        defer { none.shutdown() }
        await expectCode("E_PERMISSION") { try await none.evalForTest("host.storage.set('k', 1)") }
        let a = try instance(manifest: Self.manifest(id: "com.test.sa", storage: true))
        let b = try instance(manifest: Self.manifest(id: "com.test.sb", storage: true))
        defer { a.shutdown(); b.shutdown() }
        _ = try await a.evalForTest("host.storage.set('k', {v: 1})")
        let mine = try await a.evalForTest("host.storage.get('k').v")
        let other = try await b.evalForTest("host.storage.get('k')")
        XCTAssertEqual(mine as? Int, 1)
        XCTAssertTrue(other is NSNull)
        await expectCode("E_STORAGE_FULL") { try await a.evalForTest("host.storage.set('big', 'x'.repeat(1100000))") }
    }

    func testErrorsCarryCodes() async throws {
        let p = try instance("export default { detail(){ throw host.error('E_NOT_FOUND', 'gone') }, pages(){ return null.x } };")
        defer { p.shutdown() }
        await expectCode("E_NOT_FOUND") { try await p.call("detail", [:]) }
        await expectCode("E_INTERNAL") { try await p.call("pages", [:]) }
    }

    // MARK: host API

    func testCSSSelectorsAndHTML() async throws {
        let p = try instance()
        defer { p.shutdown() }
        let html = #"<div id='m'><ul class='l x'><li class='a'><a href='/p/1' data-x='1'>One</a></li><li><a href='/p/2' title='T2'>Two</a></li><li class='a b'><a href='https://cdn.example.com/3.jpg'>Three</a></li></ul><p>t <b>bold</b></p><img data-original='/media/photos/1/00001.webp'></div>"#
        let js = """
        (() => { const d = host.html.parse(\(String(decoding: try JSONSerialization.data(withJSONObject: [html], options: [.fragmentsAllowed]), as: UTF8.self))[0]);
          return [ d.select('li').length, d.select('ul.l.x > li.a a').map(a => a.text()).join('|'), d.select('a[href^="/p/"]').length,
                   d.select('a[href$=".jpg"]').length, d.select('a[href*="/p/2"]')[0].attr('title'), d.select('li:first-child a')[0].text(),
                   d.select('li:last-child a')[0].text(), d.select('li:nth-child(2) a')[0].text(), d.select('li:not(.a)').length,
                   d.selectFirst('#m p').text(), d.selectFirst('p').html(), d.select('a[data-x], img[data-original*="/media/photos/"]').length,
                   d.selectFirst('.nope') === null, d.select('li').map(li => li.select('a').length).join('') ] })()
        """
        let r = try await p.evalForTest(js) as? [Any]
        XCTAssertEqual(r?[0] as? Int, 3)
        XCTAssertEqual(r?[1] as? String, "One|Three")
        XCTAssertEqual(r?[2] as? Int, 2)
        XCTAssertEqual(r?[3] as? Int, 1)
        XCTAssertEqual(r?[4] as? String, "T2")
        XCTAssertEqual(r?[5] as? String, "One")
        XCTAssertEqual(r?[6] as? String, "Three")
        XCTAssertEqual(r?[7] as? String, "Two")
        XCTAssertEqual(r?[8] as? Int, 1)
        XCTAssertEqual(r?[9] as? String, "t bold")
        XCTAssertEqual(r?[10] as? String, "t <b>bold</b>")
        XCTAssertEqual(r?[11] as? Int, 2)
        XCTAssertEqual(r?[12] as? Bool, true)
        XCTAssertEqual(r?[13] as? String, "111")
    }

    func testCryptoAndCodec() async throws {
        let p = try instance()
        defer { p.shutdown() }
        let r = try await p.evalForTest("""
        (() => { const k = '0123456789abcdef', iv = 'fedcba9876543210';
          const enc = host.crypto.aes({ mode: 'cbc', op: 'encrypt', key: k, iv: iv, data: 'hello 世界', out: 'base64' });
          const dec = host.crypto.aes({ mode: 'cbc', op: 'decrypt', key: k, iv: iv, data: enc, in: 'base64' });
          return [ host.crypto.md5('abc'), host.crypto.sha256('abc').slice(0, 16), host.crypto.hmac('sha256', 'key', 'The quick brown fox jumps over the lazy dog').slice(0, 16),
                   dec, host.codec.base64Encode('hi'), host.codec.base64Decode('aGk='), host.url.resolve('https://example.com/a/b', '../c?x=1'),
                   host.url.encodeForm({ a: '1 2', b: '&' }) ] })()
        """) as? [String]
        XCTAssertEqual(r?[0], "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(r?[1], "ba7816bf8f01cfea")
        XCTAssertEqual(r?[2], "f7bc83f430538424")
        XCTAssertEqual(r?[3], "hello 世界")
        XCTAssertEqual(r?[4], "aGk=")
        XCTAssertEqual(r?[5], "hi")
        XCTAssertEqual(r?[6], "https://example.com/c?x=1")
        XCTAssertEqual(r?[7], "a=1%202&b=%26")
    }

    // MARK: manifest

    func testManifestValidation() throws {
        let base: [String: Any] = ["schema": 1, "id": "com.test.m", "name": "M", "version": "1.0.0", "author": ["name": "a"], "type": "comic", "adult": true,
                                   "minAppVersion": "1.5", "entry": "main.js", "permissions": ["http": ["example.com"]], "capabilities": ["detail", "pages"]]
        func m(_ patch: [String: Any]) throws -> PluginManifest {
            var o = base; for (k, v) in patch { o[k] = v }
            return try PluginManifest.decode(try JSONSerialization.data(withJSONObject: o))
        }
        XCTAssertEqual(try m([:]).problems(appVersion: "1.5"), [])
        XCTAssertFalse(try m([:]).prefersDirect)
        XCTAssertTrue(try m(["permissions": ["http": ["example.com"], "proxy": "direct"]]).prefersDirect)
        XCTAssertEqual(try m(["permissions": ["http": ["example.com"], "proxy": "direct"]]).problems(appVersion: "1.5"), [])
        XCTAssertEqual(try m(["permissions": ["http": ["example.com"], "proxy": "system"]]).problems(appVersion: "1.5"), [])
        XCTAssertFalse(try m(["permissions": ["http": ["example.com"], "proxy": "socks5"]]).problems(appVersion: "1.5").isEmpty)
        XCTAssertThrowsError(try m(["compat": "catvod"]), "CatVod compat mode is not supported")
        XCTAssertFalse(try m(["id": "Bad Id"]).problems(appVersion: "1.5").isEmpty)
        XCTAssertFalse(try m(["permissions": ["http": ["*"]]]).problems(appVersion: "1.5").isEmpty)
        XCTAssertFalse(try m(["permissions": ["http": ["127.0.0.1"]]]).problems(appVersion: "1.5").isEmpty)
        XCTAssertFalse(try m(["capabilities": ["detail"]]).problems(appVersion: "1.5").isEmpty)
        XCTAssertFalse(try m(["minAppVersion": "9.0"]).problems(appVersion: "1.5").isEmpty)
        XCTAssertFalse(try m(["entry": "../x.js"]).problems(appVersion: "1.5").isEmpty)
        // Integrity mismatch (object form)
        let bad = try m(["integrity": ["files": ["main.js": "sha256-AAAA"]]])
        XCTAssertThrowsError(try PluginInstaller.validate(manifest: bad, source: Data(Self.stub.utf8), origin: "test"))
        // Shorthand flat-string integrity form (e.g. moytv plugin packs)
        let goodHash = PluginManifest.fileHash(Data(Self.stub.utf8))
        let strGood = try m(["integrity": goodHash])
        XCTAssertEqual(strGood.integrity?.hash, goodHash)
        XCTAssertNoThrow(try PluginInstaller.validate(manifest: strGood, source: Data(Self.stub.utf8), origin: "test"))
        let strBad = try m(["integrity": "sha256-AAAA"])
        XCTAssertThrowsError(try PluginInstaller.validate(manifest: strBad, source: Data(Self.stub.utf8), origin: "test"))
        // Subscription relative manifest URL resolution
        var sub = PluginSubscription(url: "https://raw.githubusercontent.com/hoyittvggfh45/moytv/plugins/index.json")
        let subData = Data(#"{"name":"moytv","plugins":[{"id":"com.idj.ext.porntube","name":"PT","manifest":"porntube/porntube.idjplugin","adult":true}]}"#.utf8)
        try PluginInstaller.applySubscription(subData, to: &sub)
        XCTAssertEqual(sub.plugins.first?.manifest, "https://raw.githubusercontent.com/hoyittvggfh45/moytv/plugins/porntube/porntube.idjplugin")
        XCTAssertFalse(PluginNet.forbiddenHeaders.contains("authorization"))
        // Permission diff
        let v2 = try m(["version": "1.1.0", "permissions": ["http": ["example.com", "new.example.net"], "cloudflare": true]])
        let diff = PermissionDiff(old: try m([:]), new: v2)
        XCTAssertTrue(diff.needsConsent)
    }

    static func localPluginsDir() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("local-plugins")
    }

    func testNoBundledPluginsAndLocalPacksValidate() throws {
        // Shipped app bundle must carry ZERO third-party .idjplugin bundles or built-in manga/video sources.
        XCTAssertTrue(PluginInstaller.bundled().isEmpty, "STV/Resources/Plugins must not ship bundled third-party plugins")
        XCTAssertTrue(MangaSourceID.builtins.isEmpty, "built-in third-party manga sources must be stripped")
        XCTAssertTrue(Sites.builtinSites.isEmpty, "built-in third-party video sites must be stripped")

        let dir = Self.localPluginsDir()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "idjplugin" }) ?? []
        guard !files.isEmpty else { return }

        var foundHongguo = false
        let expectedComics: Set = [
            "com.idj.bundled.manga18fx", "com.idj.bundled.komikindo", "com.idj.bundled.jm18comic",
            "com.iduanju.comic.baozimh", "com.iduanju.comic.mangadex",
        ]
        let expectedMusic: Set = [
            "com.iduanju.music.netease", "com.iduanju.music.qq",
            "com.iduanju.music.kugou", "com.iduanju.music.qishui",
            "com.iduanju.music.catalog",
        ]
        var foundComics: Set<String> = []
        var foundMusic: Set<String> = []
        var foundNovels: Set<String> = []
        for f in files {
            let data = try Data(contentsOf: f)
            let p = try PluginInstaller.prepare(bundle: data, origin: "test")
            if p.manifest.id == "com.iduanju.hongguo" {
                foundHongguo = true
                XCTAssertFalse(p.manifest.adult)
                XCTAssertEqual(p.manifest.type, .shortdrama)
                XCTAssertTrue(p.manifest.permissions.login ?? false)
                XCTAssertEqual(p.manifest.loginUrl, "https://hongguoduanju.com/")
                XCTAssertFalse(p.manifest.cookieShareRules.isEmpty)
                let expected: Set<String> = [
                    "home", "category", "search", "suggestions", "detail", "play", "danmaku",
                    "filterPanel", "peopleRank", "person",
                    "authQrStart", "authQrPoll", "accountProfile", "accountLogout",
                    "accountHistory", "accountReportProgress", "accountFavorites", "accountSetFavorite",
                ]
                XCTAssertTrue(Set(p.exported).isSuperset(of: expected), "hongguo missing exports: \(expected.subtracting(p.exported))")
            } else if p.manifest.type == .music {
                foundMusic.insert(p.manifest.id)
                XCTAssertFalse(p.manifest.adult)
                XCTAssertTrue(Set(p.exported).isSuperset(of: ["play", "search", "charts", "lyrics"]), "\(f.lastPathComponent): \(p.exported)")
                if p.manifest.id == "com.iduanju.music.netease" {
                    XCTAssertTrue(Set(p.exported).isSuperset(of: ["authQrStart", "authQrPoll", "accountProfile", "accountPlaylists", "daily", "fm", "artist", "album"]))
                }
            } else if p.manifest.type == .novel {
                foundNovels.insert(p.manifest.id)
                // SPEC_ZH §6.6: a novel plugin must export the reading chain; discovery is optional.
                XCTAssertTrue(Set(p.exported).isSuperset(of: ["detail", "chapters", "content"]), "\(f.lastPathComponent): \(p.exported)")
                XCTAssertFalse(p.manifest.adult)
            } else {
                if expectedComics.contains(p.manifest.id) { foundComics.insert(p.manifest.id) }
                let last = p.manifest.type == .comic ? "pages" : "play"
                XCTAssertTrue(Set(p.exported).isSuperset(of: ["home", "category", "search", "detail", last]), "\(f.lastPathComponent): \(p.exported)")
            }
        }
        XCTAssertTrue(foundHongguo, "local-plugins/hongguo.idjplugin must be present and valid")
        XCTAssertEqual(foundComics, expectedComics)
        XCTAssertEqual(foundMusic, expectedMusic)
        // local-plugins/ is gitignored; a novel pack is validated when present (SPEC_ZH §6.6).
        if !foundNovels.isEmpty {
            XCTAssertTrue(
                foundNovels.isSubset(of: ["com.iduanju.novel.fanqie"]),
                "unexpected novel packs: \(foundNovels)"
            )
            XCTAssertFalse(foundNovels.isEmpty, "novel packs should be present")
        }
    }

    func testLoginUrlAndCookieShareManifestValidation() throws {
        func m(_ perms: [String: Any], loginUrl: String? = nil) throws -> PluginManifest {
            var o: [String: Any] = [
                "schema": 1, "id": "com.test.login", "name": "L", "version": "1.0.0",
                "author": ["name": "t"], "type": "shortdrama", "adult": false,
                "minAppVersion": "1.6", "entry": "main.js",
                "permissions": perms, "capabilities": ["home", "detail", "play"],
            ]
            if let loginUrl { o["loginUrl"] = loginUrl }
            return try PluginManifest.decode(try JSONSerialization.data(withJSONObject: o))
        }
        let validPerms: [String: Any] = [
            "http": ["auth.example.com", "api.example.com"],
            "login": true,
            "cookieShare": [["from": "auth.example.com", "to": ["api.example.com"], "names": ["sessionid", "uid_tt"]]],
        ]
        XCTAssertEqual(try m(validPerms, loginUrl: "https://auth.example.com/login").problems(appVersion: "1.6.49"), [])

        // cookieShare without login=true must fail
        var noLogin = validPerms; noLogin["login"] = false
        XCTAssertFalse(try m(noLogin).problems(appVersion: "1.6.49").isEmpty)

        // cookieShare target outside permissions.http must fail
        var badTo = validPerms
        badTo["cookieShare"] = [["from": "auth.example.com", "to": ["evil.net"], "names": ["sessionid"]]]
        XCTAssertFalse(try m(badTo).problems(appVersion: "1.6.49").isEmpty)

        // wildcard cookie name must fail
        var wildcardName = validPerms
        wildcardName["cookieShare"] = [["from": "auth.example.com", "to": ["api.example.com"], "names": ["*"]]]
        XCTAssertFalse(try m(wildcardName).problems(appVersion: "1.6.49").isEmpty)

        // non-https or unapproved loginUrl must fail
        XCTAssertFalse(try m(validPerms, loginUrl: "http://auth.example.com/").problems(appVersion: "1.6.49").isEmpty)
        XCTAssertFalse(try m(validPerms, loginUrl: "https://evil.net/").problems(appVersion: "1.6.49").isEmpty)

        // PermissionDiff detects added cookieShare rules
        let baseM = try m(["http": ["auth.example.com", "api.example.com"], "login": true])
        let upgradedM = try m(validPerms)
        XCTAssertTrue(PermissionDiff(old: baseM, new: upgradedM).needsConsent)
    }

    func testCookieShareForwardingAndSessionCookiePersistence() async throws {
        var seen: [URLRequest] = []
        PluginFixtures.responder = { r in
            guard let h = r.url?.host, h == "example.com" || h.hasSuffix(".example.com") else { return nil }
            seen.append(r)
            return PluginFixtures.Reply(status: 200, headers: ["content-type": "application/json"], body: Data(#"{"ok":true}"#.utf8))
        }
        let manifestData = try JSONSerialization.data(withJSONObject: [
            "schema": 1, "id": "com.test.share", "name": "Share", "version": "1.0.0",
            "author": ["name": "t"], "type": "shortdrama", "adult": false,
            "minAppVersion": "1.6", "entry": "main.js",
            "permissions": [
                "http": ["auth.example.com", "api.example.com", "other.example.com"],
                "login": true,
                "cookieShare": [["from": "auth.example.com", "to": ["api.example.com"], "names": ["sessionid", "uid_tt"]]],
            ],
            "capabilities": ["home", "detail", "play"],
        ])
        let m = try PluginManifest.decode(manifestData)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = try PluginInstance(manifest: m, source: "export default { home(){}, detail(){}, play(){} };", dir: dir, settings: [:], extraDomains: [], learnedUA: nil)
        defer { p.shutdown() }

        // Check new host capabilities are advertised
        let caps = try await p.evalForTest("[host.has('http.direct'), host.has('cookieShare'), host.has('cookie'), host.has('http.cookies')]") as? [Bool]
        XCTAssertEqual(caps, [true, true, true, true])

        // Add session cookies (no Expires) to auth.example.com
        p.host.net.jar.add([
            HTTPCookie(properties: [.domain: "auth.example.com", .path: "/", .name: "sessionid", .value: "S1", .secure: "TRUE"])!,
            HTTPCookie(properties: [.domain: "auth.example.com", .path: "/", .name: "uid_tt", .value: "U1", .secure: "TRUE"])!,
            HTTPCookie(properties: [.domain: "auth.example.com", .path: "/", .name: "private_only", .value: "NOPE", .secure: "TRUE"])!,
        ])

        // host.cookie.get sees shared cookies for api.example.com, never private_only; host.cookie.set persists client cookies
        let gotSid = try await p.evalForTest("host.cookie.get('https://api.example.com/me', 'sessionid')") as? String
        XCTAssertEqual(gotSid, "S1")
        let gotPriv = try await p.evalForTest("host.cookie.get('https://api.example.com/me', 'private_only')")
        XCTAssertTrue(gotPriv == nil || gotPriv is NSNull)
        _ = try await p.evalForTest("host.cookie.set('https://api.example.com/', 'os', 'pc')")
        let gotOs = try await p.evalForTest("host.cookie.get('https://api.example.com/', 'os')") as? String
        XCTAssertEqual(gotOs, "pc")

        _ = try await p.evalForTest("(async () => (await host.http.get('https://api.example.com/me', { direct: true, cookies: { appver: '3.1.17', sessionid: 'IGNORED' } })).status)()")
        _ = try await p.evalForTest("(async () => (await host.http.get('https://other.example.com/me')).status)()")

        XCTAssertEqual(seen.count, 2)
        let apiCookie = seen[0].value(forHTTPHeaderField: "Cookie") ?? ""
        XCTAssertTrue(apiCookie.contains("sessionid=S1"), "got: \(apiCookie)")
        XCTAssertFalse(apiCookie.contains("sessionid=IGNORED"), "jar cookie must win over extra cookies: \(apiCookie)")
        XCTAssertTrue(apiCookie.contains("uid_tt=U1"), "got: \(apiCookie)")
        XCTAssertTrue(apiCookie.contains("os=pc"), "got: \(apiCookie)")
        XCTAssertTrue(apiCookie.contains("appver=3.1.17"), "got: \(apiCookie)")
        XCTAssertFalse(apiCookie.contains("private_only"), "must not forward unlisted cookie: \(apiCookie)")
        XCTAssertNil(seen[1].value(forHTTPHeaderField: "Cookie"), "other.example.com must receive no shared cookies")

        // Session cookies persist to cookies.plist when login=true, and survive reload
        let reloadedJar = PluginCookieJar(file: dir.appendingPathComponent("cookies.plist"), persistSessionCookies: true)
        let restoredNames = Set(reloadedJar.cookies(for: URL(string: "https://api.example.com/me")!, shareRules: m.cookieShareRules).map(\.name))
        XCTAssertEqual(restoredNames, ["sessionid", "uid_tt", "os"])

        // Portable JSON export/import round-trip + clear
        let exported = try XCTUnwrap(reloadedJar.exportJSONData())
        let freshJar = PluginCookieJar(file: nil, persistSessionCookies: true)
        freshJar.importJSONData(exported)
        XCTAssertEqual(Set(freshJar.cookies(for: URL(string: "https://api.example.com/me")!, shareRules: m.cookieShareRules).map(\.name)), ["sessionid", "uid_tt", "os"])
        reloadedJar.clear()
        XCTAssertTrue(reloadedJar.all.isEmpty)
    }

    func testInstallerRejectsUnsafeRedirectsAndHeaders() async throws {
        for url in ["http://example.org/x","https://u:p@example.org/x","https://127.0.0.1/x","https://example.org:8443/x"] {
            XCTAssertThrowsError(try PluginInstaller.checkedDownloadURL(url))
        }
        var calls=0
        PluginFixtures.responder={ request in calls+=1;return .init(status:302,headers:["Location":"http://127.0.0.1/private"],body:Data()) }
        defer {PluginFixtures.responder=nil}
        do { _=try await PluginInstaller.download("https://example.org/start",limit:1024);XCTFail("unsafe redirect accepted") } catch {}
        XCTAssertEqual(calls,1,"must reject redirected target before any fetch")
        let headers=PluginOut.headers(["Referer":"safe\r\nInjected: yes","User-Agent":"safe","Authorization":"not allowed"])
        XCTAssertNil(headers["Referer"]);XCTAssertNil(headers["Authorization"]);XCTAssertEqual(headers["User-Agent"],"safe")
    }

    func testAIMirrorRequiresCatalogNotLandingPage() {
        XCTAssertFalse(HuangguoClient.isAICatalogResponse(status:200,data:Data("<title>最新地址入口</title><div class='hg-drama-card'>".utf8)))
        XCTAssertFalse(HuangguoClient.isAICatalogResponse(status:404,data:Data(#"{"data":{"items":[]}}"#.utf8)))
        XCTAssertFalse(HuangguoClient.isAICatalogResponse(status:200,data:Data(#"{"data":{}}"#.utf8)))
        XCTAssertTrue(HuangguoClient.isAICatalogResponse(status:200,data:Data(#"{"data":{"items":[]}}"#.utf8)))
    }

    func testOptInHuangguoAIReadOnlyPipeline() async throws {
        guard ProcessInfo.processInfo.environment["STV_COMPAT_AI"] == "1" else { throw XCTSkip("set STV_COMPAT_AI") }
        let channel = try XCTUnwrap(HuangguoClient.aiChannels.first { $0.slug == "ai-duanju" })
        let list = try await HuangguoClient.shared.list(channel,page:1)
        let first = try XCTUnwrap(list.items.first)
        let detail = try await HuangguoClient.shared.detail(first)
        let ep = try XCTUnwrap(detail.episodes.first)
        let result = try await HuangguoClient.shared.resolve(seriesId:first.seriesId,episode:ep)
        let stream = try XCTUnwrap(result.streams.first)
        let url = try XCTUnwrap(URL(string:stream.url))
        var request = URLRequest(url:url)
        for (k,v) in stream.headers { request.setValue(v,forHTTPHeaderField:k) }
        let (data,response) = try await URLSession.shared.data(for:request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let report:[String:Any] = ["list":list.items.count,"id":first.seriesId,"chapters":detail.episodes.count,"mediaHost":url.host ?? "","mediaPath":url.path,"status":status,"isHLS":String(decoding:data.prefix(16),as:UTF8.self).hasPrefix("#EXTM3U"),"bytes":data.count]
        if let dir=ProcessInfo.processInfo.environment["STV_SHOT_DIR"] { try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:dir).appendingPathComponent("ios-ai-native-metadata.json")) }
        XCTAssertEqual(status,200)
        XCTAssertTrue(String(decoding:data,as:UTF8.self).hasPrefix("#EXTM3U"))
    }

    @MainActor func testOptInM3UBundleThroughNativeRuntime() async throws {
        guard let path = ProcessInfo.processInfo.environment["STV_COMPAT_BUNDLE"] else { throw XCTSkip("set STV_COMPAT_BUNDLE for reviewed M3U sample") }
        let pending = try PluginInstaller.prepare(bundle: Data(contentsOf: URL(fileURLWithPath: path)), origin: "compatibility-test")
        try PluginStore.shared.commit(pending)
        let p = JSVideoProvider(source: .plugin(pending.manifest.id))
        let list = try await p.list(SiteCategory(id: JSVideoProvider.homeID, title: "", path: ""), page: 1)
        XCTAssertEqual(list.items.count, 1)
        let first = try XCTUnwrap(list.items.first)
        XCTAssertTrue(first.title.contains("Big Buck Bunny"))
        let search = try await p.search("Bunny", page: 1)
        XCTAssertEqual(search.items.count, 1)
        let detail = try await p.detail(first)
        let video = try await p.resolve(first, XCTUnwrap(detail.episodes.first))
        let streamURL = try XCTUnwrap(video.url)
        XCTAssertEqual(URL(string: streamURL)?.host, "test-streams.mux.dev")
        let (data, response) = try await URLSession.shared.data(from: XCTUnwrap(URL(string: streamURL)))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).hasPrefix("#EXTM3U"))
        PluginRuntime.unload(pending.manifest.id)
        XCTAssertNotNil(PluginStore.snapshot(pending.manifest.id), "installation persists after engine unload")
        let again = try await p.search("Bunny", page: 1)
        XCTAssertEqual(again.items.count, 1)
    }

    @MainActor func testSubscriptionRefreshPersistsAndRejectsForeignUpdate() async throws {
        let url="https://compat.example.org/sub/list.json"
        var body=Data(#"{"name":"v1","plugins":[{"id":"com.example.catalog","manifest":"plugins/manifest.json","version":"1.0.0"}]}"#.utf8)
        PluginFixtures.responder={request in request.url?.absoluteString==url ? .init(body:body) : nil}
        let store=PluginStore.shared
        defer{store.removeSubscription(url);PluginFixtures.responder=nil}
        try await store.addSubscription(url)
        var current=try XCTUnwrap(store.subscriptions.first{$0.url==url})
        XCTAssertEqual(current.plugins.first?.manifest,"https://compat.example.org/sub/plugins/manifest.json")
        body=Data(#"{"name":"v2","plugins":[{"id":"com.example.catalog","manifest":"plugins/manifest.json","version":"1.1.0"}]}"#.utf8)
        await store.refreshSubscriptions()
        current=try XCTUnwrap(store.subscriptions.first{$0.url==url})
        XCTAssertEqual(current.name,"v2");XCTAssertEqual(current.plugins.first?.version,"1.1.0")
        body=Data(#"{"sites":[],"spider":"https://example.org/spider.jar"}"#.utf8)
        await store.refreshSubscriptions()
        current=try XCTUnwrap(store.subscriptions.first{$0.url==url})
        XCTAssertEqual(current.name,"v2");XCTAssertEqual(current.plugins.count,1)
        XCTAssertTrue(current.error?.contains("TVBox")==true)
        let persisted=try JSONDecoder().decode([PluginSubscription].self,from:XCTUnwrap(UserDefaults.standard.data(forKey:PluginStore.subsKey)))
        XCTAssertEqual(persisted.first{$0.url==url}?.plugins.first?.version,"1.1.0")
        XCTAssertNil(PluginStore.snapshot("com.example.catalog"),"a subscription refresh must not auto-install executable plugins")
    }

    func testSubscriptionRejectsForeignWithoutClobberingCache() throws {
        var sub = PluginSubscription(url: "https://example.org/sub.json")
        try PluginInstaller.applySubscription(Data(#"{"name":"good","plugins":[{"id":"com.example.a","manifest":"a.json"}]}"#.utf8), to: &sub)
        for text in [#"{}"#, #"{"sites":[],"spider":"https://example.org/a.jar"}"#,
                     #"{"sourceUrl":"https://example.org/rss","ruleArticles":"item"}"#,
                     #"{"plugins":{}}"#, #"{"plugins":null}"#] {
            XCTAssertThrowsError(try PluginInstaller.applySubscription(Data(text.utf8), to: &sub))
            XCTAssertEqual(sub.name, "good")
            XCTAssertEqual(sub.plugins.count, 1)
        }
        try PluginInstaller.applySubscription(Data(#"{"plugins":[]}"#.utf8), to: &sub)
        XCTAssertTrue(sub.plugins.isEmpty, "an explicitly empty idj1 subscription is still valid")
    }

    // MARK: bundled comic plugins against saved pages (offline)

    @MainActor func install(_ name: String) throws -> MangaSourceID {
        let file = Self.localPluginsDir().appendingPathComponent("\(name).idjplugin")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "external local-plugins/\(name).idjplugin not present")
        let data = try Data(contentsOf: file)
        let pending = try PluginInstaller.prepare(bundle: data, origin: "test")
        PluginRuntime.unload(pending.manifest.id)
        try PluginStore.shared.commit(pending)
        PluginStore.shared.setEnabled(pending.manifest.id, true)
        return .plugin(pending.manifest.id)
    }

    @MainActor func testManga18fxPlugin() async throws {
        PluginFixtures.responder = Self.responder([
            "https://manga18fx.com/manga/secret-class-01/chapter": "manga18fx/chapter.html", "https://manga18fx.com/manga/": "manga18fx/detail.html",
            "https://manga18fx.com/search": "manga18fx/search.html", "https://manga18fx.com/page/": "manga18fx/page2.html", "https://manga18fx.com/": "manga18fx/home.html"])
        let src = try install("manga18fx")
        let p = JSComicProvider(source: src)
        let home = try await p.list(MangaCategory(id: JSComicProvider.homeID, title: ""), page: 1)
        XCTAssertGreaterThan(home.items.count, 10)
        XCTAssertTrue(home.items.allSatisfy { $0.cover.hasPrefix(PluginMedia.scheme) })
        XCTAssertGreaterThan(p.categories.count, 5, "categories cached from home()")
        let page2 = try await p.list(MangaCategory(id: "latest", title: ""), page: 2)
        XCTAssertFalse(page2.items.isEmpty)
        let s = try await p.search("love", page: 1)
        XCTAssertFalse(s.items.isEmpty)
        let d = try await p.detail(MangaItem(source: src, mangaId: "secret-class-01", title: "x", cover: ""))
        XCTAssertEqual(d.item.title, "Secret Class")
        XCTAssertGreaterThan(d.chapters.count, 10)
        XCTAssertEqual(d.chapters.first?.chapterId, "secret-class-01/chapter-1", "old → new order")
        let pages = try await p.pages(d.item, d.chapters[0])
        XCTAssertGreaterThan(pages.count, 5)
        let ref = try XCTUnwrap(PluginMedia.parse(pages[0]))
        XCTAssertEqual(ref.url.host, "img01.manga18fx.com")
        XCTAssertEqual(ref.headers["Referer"], "https://manga18fx.com/")
        XCTAssertNil(ref.transform)
    }

    @MainActor func testKomikindoPlugin() async throws {
        PluginFixtures.responder = Self.responder([
            "https://komikindo.click/manga/?": "komikindo/list.html", "https://komikindo.click/manga/": "komikindo/detail.html",
            "https://komikindo.click/?s=": "komikindo/search.html", "https://komikindo.click/ane-haha": "komikindo/chapter.html"])
        let src = try install("komikindo")
        let p = JSComicProvider(source: src)
        let home = try await p.list(MangaCategory(id: JSComicProvider.homeID, title: ""), page: 1)
        XCTAssertGreaterThan(home.items.count, 10)
        XCTAssertTrue(home.hasMore)
        let s = try await p.search("love", page: 1)
        XCTAssertFalse(s.items.isEmpty)
        let d = try await p.detail(MangaItem(source: src, mangaId: "ane-haha-kankei-kai-hiroyuki", title: "x", cover: ""))
        XCTAssertEqual(d.chapters.count, 4)
        XCTAssertEqual(d.chapters.first?.chapterId, "ane-haha-kankei-kai-hiroyuki-chapter-1")
        XCTAssertEqual(d.status, "连载中")
        let pages = try await p.pages(d.item, d.chapters[3])
        XCTAssertGreaterThan(pages.count, 3)
        let ref = try XCTUnwrap(PluginMedia.parse(pages[0]))
        XCTAssertEqual(ref.url.scheme, "https", "http image URLs are upgraded")
        XCTAssertEqual(ref.url.host, "linksaya.com")
        XCTAssertEqual(ref.headers["Referer"], "https://komikindo.click/")
    }

    @MainActor func testJM18comicPluginWithScrambleDescriptor() async throws {
        PluginFixtures.responder = Self.responder([
            "https://18comic.ink/albums": "jm/albums.html", "https://18comic.ink/album/": "jm/album.html", "https://18comic.ink/photo/": "jm/photo.html",
            "https://18comic.ink/search/": "jm/search.html", "https://jmcomicgo.org/": "jm/publish.html"])
        let src = try install("jm18comic")
        let p = JSComicProvider(source: src)
        let home = try await p.list(MangaCategory(id: JSComicProvider.homeID, title: ""), page: 1)
        XCTAssertGreaterThan(home.items.count, 20)
        XCTAssertTrue(home.hasMore)
        let d = try await p.detail(MangaItem(source: src, mangaId: "1254979", title: "x", cover: ""))
        XCTAssertFalse(d.item.title.isEmpty)
        XCTAssertGreaterThan(d.chapters.count, 5)
        XCTAssertEqual(d.chapters.first?.chapterId, "1254979")
        let pages = try await p.pages(d.item, d.chapters[0])
        XCTAssertGreaterThan(pages.count, 10)
        // Published algorithm (JMComic-Crawler-Python get_num): aid 1254979 ≥ 421926 → x = 8;
        // md5("1254979" + "00001") ends in "9" → (57 % 8) * 2 + 2 = 4; "00002" ends in "b" → (98 % 8) * 2 + 2 = 6.
        let segs = pages.prefix(3).map { (PluginMedia.parse($0)?.transform?["segments"] as? Int) ?? -1 }
        XCTAssertEqual(segs, [4, 6, 4])
        XCTAssertEqual(PluginMedia.parse(pages[0])?.transform?["type"] as? String, "stripes")
        XCTAssertTrue(PluginMedia.parse(pages[0])?.url.host?.hasSuffix("18comic.ink") ?? false)
    }

    // MARK: JM stripes (native)

    func testStripePlanMatchesReferenceAlgorithm() {
        // Reference (Python decode_and_save) for h = 1003, num = 8: over = 3, move = 125.
        let plan = ImageStripes.plan(height: 1003, segments: 8)
        XCTAssertEqual(plan.count, 8)
        XCTAssertEqual(plan[0].src, 875); XCTAssertEqual(plan[0].dst, 0); XCTAssertEqual(plan[0].h, 128)
        XCTAssertEqual(plan[1].src, 750); XCTAssertEqual(plan[1].dst, 128); XCTAssertEqual(plan[1].h, 125)
        XCTAssertEqual(plan[7].src, 0); XCTAssertEqual(plan[7].dst, 878); XCTAssertEqual(plan[7].h, 125)
        XCTAssertEqual(plan.map(\.h).reduce(0, +), 1003)
        XCTAssertTrue(ImageStripes.plan(height: 100, segments: 0).isEmpty)
    }

    func testStripeUnscrambleRoundTrip() throws {
        // Synthetic image: every row has a distinct color, so any misplaced band shows up.
        let w = 7, h = 1003
        let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { ctx in
            for y in 0..<h {
                UIColor(red: CGFloat(y % 256) / 255, green: CGFloat((y / 256) * 60) / 255, blue: 0.5, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: y, width: w, height: 1))
            }
        }.cgImage!
        for n in [2, 4, 6, 8, 10, 16] {
            let scrambled = try XCTUnwrap(ImageStripes.scramble(img, segments: n))
            let restored = try XCTUnwrap(ImageStripes.unscramble(scrambled, segments: n))
            XCTAssertEqual(rows(restored), rows(img), "segments=\(n)")
            XCTAssertNotEqual(rows(scrambled), rows(img))
        }
        // Through the PluginMedia transform path (encoded → decoded image data).
        let png = UIImage(cgImage: try XCTUnwrap(ImageStripes.scramble(img, segments: 6))).pngData()!
        let out = try PluginMedia.apply(["type": "stripes", "segments": 6], png)
        let back = try XCTUnwrap(UIImage(data: out)?.cgImage)
        XCTAssertEqual(back.height, h)
        let a = rows(back), b = rows(img)
        let close = zip(a, b).filter { abs(Int($0.0) - Int($0.1)) <= 3 }.count   // JPEG re-encode tolerance
        XCTAssertGreaterThan(Double(close) / Double(h), 0.97)
    }

    /// Red channel of the middle pixel in each row.
    private func rows(_ img: CGImage) -> [UInt8] {
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (0..<h).map { buf[($0 * w + w / 2) * 4] }
    }

    func testMediaRefRoundTripDropsUnsafeHeaders() {
        let r = PluginMedia.ref(plugin: "com.a.b", url: "https://img.example.com/1.jpg?x=1", headers: ["Referer": "https://example.com/", "Cookie": "x", "Authorization": "y"],
                                transform: ["type": "stripes", "segments": 4])
        let p = PluginMedia.parse(r)
        XCTAssertEqual(p?.plugin, "com.a.b")
        XCTAssertEqual(p?.url.absoluteString, "https://img.example.com/1.jpg?x=1")
        XCTAssertEqual(p?.headers, ["Referer": "https://example.com/"])
        XCTAssertEqual(p?.transform?["segments"] as? Int, 4)
    }

    // MARK: content filter

    /// 词表交给用户维护后：默认种子仍是同一份，自定义词立即生效，清空即不再命中，恢复默认回到出厂表。
    func testContentFilterIsUserConfigurable() {
        let suite = UserDefaults(suiteName: "ContentFilterTests-\(UUID().uuidString)")!
        let store = ContentFilterStore(defaults: suite)
        XCTAssertEqual(store.cjk, ContentFilterStore.defaultCJK)
        XCTAssertTrue(store.rules.blocks(["萝莉"]))

        store.save(cjk: ["自定义词"], latin: [], nonConsent: [])
        XCTAssertTrue(store.rules.blocks(["这是自定义词"]))
        XCTAssertFalse(store.rules.blocks(["萝莉"]), "用户删掉的词不应再命中")
        XCTAssertNil(store.rules.latinRegex, "空拉丁表不能退化成匹配一切")
        XCTAssertFalse(store.isDefault)
        XCTAssertTrue(store.isMinorsFilterOff == false)

        // 持久化到同一 suite 的新实例读回同样的词表。
        XCTAssertEqual(ContentFilterStore(defaults: suite).cjk, ["自定义词"])

        store.save(cjk: [], latin: [], nonConsent: [])
        XCTAssertTrue(store.isMinorsFilterOff)
        XCTAssertFalse(store.rules.blocks(["萝莉"]))

        store.resetToDefaults()
        XCTAssertTrue(store.isDefault)
        XCTAssertTrue(store.rules.blocks(["萝莉"]))
        XCTAssertTrue(store.rules.blocksWithTheme(["普通标题", "迷奸"]))

        store.save(cjk: [], latin: [], nonConsent: [])
        XCTAssertFalse(store.rules.blocksWithTheme(["迷奸"]), "非自愿表也随用户清空失效")
    }

    func testContentFilterParseNormalizesInput() {
        XCTAssertEqual(ContentFilterStore.parse("loli\n正太，joshi kousei\n\n"), ["loli", "正太", "joshi kousei"])
        XCTAssertEqual(ContentFilterStore.parse("JK制服\njk\nJK制服"), ["JK制服", "jk"])
        XCTAssertEqual(ContentFilterStore.normalize(["  ", "\t"]), [])
    }

    func testMinorsFilter() {
        for blocked in [["Loli Collection"], ["x", "lolicon"], ["正太"], ["萝莉"], ["蘿莉"], ["Schoolgirl"], ["school-girl"], ["age_regression"],
                        ["未成年"], ["女子高生"], ["JK"], ["ロリ"], ["Hasunosora Jogakuin"], ["little girl"]] {
            XCTAssertTrue(ContentFilter.isBlocked(blocked), "\(blocked)")
        }
        for ok in [["Secret Class"], ["MILF"], ["Childhood Friend Romance"].map { _ in "Mature" }, ["Kids Return".replacingOccurrences(of: "Kids", with: "Adults")],
                   ["Minority Report".replacingOccurrences(of: "Minority", with: "Majority")], ["Jake"], ["Japanese"], ["school life"], ["女大學生"]] {
            XCTAssertFalse(ContentFilter.isBlocked(ok), "\(ok)")
        }
    }

    func testAESGCMWithAADRoundTripAndRejection() throws {
        let key = try PluginCrypto.hash(alg: "sha256", Data("htv-insecure-handshake-v1".utf8))
        let iv = Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
        let aad = Data("htv-insecure-v1".utf8)
        let plain = Data(#"{"directive":"htv_player_handshake","slug":"test"}"#.utf8)
        let ct = try PluginCrypto.aes(encrypt: true, mode: "gcm", key: key, iv: iv, data: plain, padding: false, aad: aad)
        XCTAssertEqual(ct.count, plain.count + 16)
        let dec = try PluginCrypto.aes(encrypt: false, mode: "gcm", key: key, iv: iv, data: ct, padding: false, aad: aad)
        XCTAssertEqual(dec, plain)
        XCTAssertThrowsError(try PluginCrypto.aes(encrypt: false, mode: "gcm", key: key, iv: iv, data: ct, padding: false, aad: Data("wrong-aad".utf8)))
    }

    func testLocalHLSProxyUnwrapRoUdPNG() throws {
        func makeRoUdPNG(flag: UInt8, body: Data) -> Data {
            var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            var payload = Data([flag])
            payload.append(body)
            var len = UInt32(payload.count).bigEndian
            png.append(Data(bytes: &len, count: 4))
            png.append(Data("roUd".utf8))
            png.append(payload)
            png.append(Data([0, 0, 0, 0]))
            return png
        }
        // 1. Flag 0x00 raw MPEG-TS payload
        let ts = Data([0x47, 0x40, 0x11, 0x10] + Array(repeating: UInt8(0xAA), count: 184))
        XCTAssertEqual(LocalHLSProxy.unwrapRoUdPNG(makeRoUdPNG(flag: 0x00, body: ts)), ts)
        // 2. Flag 0x01 raw-deflate compressed #EXTM3U playlist
        let m3u8 = Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:6.0,\nhttps://cdn.example.com/seg0.png\n#EXT-X-ENDLIST\n".utf8)
        let deflated = try (m3u8 as NSData).compressed(using: .zlib) as Data
        XCTAssertEqual(LocalHLSProxy.unwrapRoUdPNG(makeRoUdPNG(flag: 0x01, body: deflated)), m3u8)
        // 3. Non-PNG bytes pass through untouched
        XCTAssertEqual(LocalHLSProxy.unwrapRoUdPNG(m3u8), m3u8)
    }

    func testMangaProgressLWWDeleteAndResurrect() {
        let m1 = MangaItem(source: .plugin("com.test.c"), mangaId: "m1", title: "漫画A", cover: "")
        let m2 = MangaItem(source: .plugin("com.test.c"), mangaId: "m2", title: "漫画B", cover: "")
        let p1 = MangaProgress(item: m1, chapterId: "c1", chapterTitle: "第1话", chapterIndex: 0, page: 3, pageCount: 10, updatedAt: Date(timeIntervalSince1970: 1.0))
        let p2 = MangaProgress(item: m2, chapterId: "c2", chapterTitle: "第2话", chapterIndex: 1, page: 5, pageCount: 12, updatedAt: Date(timeIntervalSince1970: 1.5))

        // Device A deleted m1 at t=2000ms; Device B syncs stale p1 (t=1000ms) -> must stay deleted
        let (merged, meta) = MangaStore.mergeProgress(
            local: [m1.id: p1, m2.id: p2],
            localMeta: MangaProgressMeta(),
            incoming: [m2.id: p2],
            incomingMeta: MangaProgressMeta(deleted: [m1.id: 2000])
        )
        XCTAssertNil(merged[m1.id])
        XCTAssertNotNil(merged[m2.id])
        XCTAssertEqual(meta.deleted[m1.id], 2000)

        // Reading m1 again at t=3000ms revives it cleanly and clears the older tombstone
        let p1New = MangaProgress(item: m1, chapterId: "c3", chapterTitle: "第3话", chapterIndex: 2, page: 1, pageCount: 8, updatedAt: Date(timeIntervalSince1970: 3.0))
        let (revived, metaRevived) = MangaStore.mergeProgress(
            local: [m1.id: p1New, m2.id: p2],
            localMeta: meta,
            incoming: [m2.id: p2],
            incomingMeta: MangaProgressMeta(deleted: [m1.id: 2000])
        )
        XCTAssertEqual(revived[m1.id]?.chapterId, "c3")
        XCTAssertNil(metaRevived.deleted[m1.id])
    }

    func testSearchResultGrouperNormalizesAndPreservesSeasons() {
        XCTAssertEqual(SearchResultGrouper.normalizeTitle("庆余年（HD国语）"), SearchResultGrouper.normalizeTitle("庆余年 4K"))
        XCTAssertEqual(SearchResultGrouper.normalizeTitle("庆余年 第二季 [1080P]"), SearchResultGrouper.normalizeTitle("庆余年第2季"))
        XCTAssertNotEqual(SearchResultGrouper.normalizeTitle("庆余年第一季"), SearchResultGrouper.normalizeTitle("庆余年第二季"))

        let sA = HGSeries(source: .plugin("com.a"), seriesId: "1", title: "庆余年（HD）", cover: "", episodeCount: 30)
        let sB = HGSeries(source: .plugin("com.b"), seriesId: "2", title: "庆余年 4K", cover: "https://img.example.com/1.jpg", episodeCount: 46)
        let sC = HGSeries(source: .plugin("com.c"), seriesId: "3", title: "庆余年第二季", cover: "https://img.example.com/2.jpg", episodeCount: 36)

        let groups = SearchResultGrouper.group([sA, sB, sC], pinnedSourceRawValues: ["p.com.b"])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].sourceCount, 2)
        XCTAssertEqual(groups[0].primary.seriesId, "2", "pinned + cover + higher episodeCount wins primary")
        XCTAssertEqual(groups[1].sourceCount, 1)
        XCTAssertEqual(groups[1].primary.seriesId, "3")
    }

    @MainActor func testDetailBlocksAndIsHomeCategory() async throws {
        PluginFixtures.responder = { _ in PluginFixtures.Reply(status: 200, body: Data()) }
        NetGuard.resolverOverride = { _ in ["93.184.216.34"] }
        let srcCode = """
        export default {
          async home() {
            return {
              categories: [
                { id: 'home', name: '首页', isHome: true },
                { id: 'hot', name: '热门' }
              ],
              items: [{ id: 'p1', title: '测试图文帖', cover: 'https://cdn.example.com/c.jpg' }]
            };
          },
          async detail({ id }) {
            if (id === 'col1') {
              return {
                title: '专题合集',
                mode: 'list',
                items: [
                  { id: 'p1', title: '子条目一', cover: 'https://cdn.example.com/c.jpg' },
                  { id: 'p1', title: '子条目一重复' },
                  { id: 'p2', title: '子条目二' }
                ]
              };
            }
            return {
              title: '测试图文帖',
              cover: 'https://cdn.example.com/c.jpg',
              blocks: [
                { type: 'text', text: '小标题', style: 'heading' },
                { type: 'text', text: '第一段正文\\n保留换行' },
                { type: 'image', url: 'https://cdn.example.com/1.jpg', caption: '配图1' },
                { type: 'image', url: 'https://evil.invalid/hack.jpg' },
                { type: 'video', url: 'https://cdn.example.com/v1.m3u8', format: 'hls', poster: 'https://cdn.example.com/p1.jpg', caption: '视频1' },
                { type: 'video', url: 'http://127.0.0.1/local.mp4' }
              ]
            };
          },
          async play() { return { streams: [] }; }
        };
        """
        let manifestObj: [String: Any] = [
            "schema": 1, "id": "com.test.blocks", "name": "BlocksTest", "version": "1.0.0",
            "author": ["name": "t"], "type": "video", "adult": false, "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": ["http": ["example.com", "*.example.com"], "media": ["cdn.example.com"]],
            "capabilities": ["home", "detail", "play"],
        ]
        let bundleData = try JSONSerialization.data(withJSONObject: ["manifest": manifestObj, "files": ["main.js": srcCode]])
        let pending = try PluginInstaller.prepare(bundle: bundleData, origin: "test")
        PluginRuntime.unload(pending.manifest.id)
        try PluginStore.shared.commit(pending)
        PluginStore.shared.setEnabled(pending.manifest.id, true)
        defer { PluginStore.shared.uninstall(pending.manifest.id) }

        let prov = JSVideoProvider(source: .plugin("com.test.blocks"))
        _ = try await prov.list(SiteCategory(id: JSVideoProvider.homeID, title: "推荐", path: JSVideoProvider.homeID), page: 1)
        XCTAssertEqual(prov.categories.map(\.title), ["首页", "热门"], "isHome category suppresses synthetic 推荐")

        let detail = try await prov.detail(HGSeries(source: .plugin("com.test.blocks"), seriesId: "p1", title: "测试图文帖", cover: ""))
        XCTAssertEqual(detail.blocks.count, 4, "unauthorized image and local video must be dropped")
        if case .text(let t, let heading) = detail.blocks[0].kind {
            XCTAssertEqual(t, "小标题")
            XCTAssertTrue(heading)
        } else { XCTFail("expected heading block") }
        if case .text(let t, let heading) = detail.blocks[1].kind {
            XCTAssertTrue(t.contains("\n"))
            XCTAssertFalse(heading)
        } else { XCTFail("expected body block") }
        if case .image(_, let caption) = detail.blocks[2].kind {
            XCTAssertEqual(caption, "配图1")
        } else { XCTFail("expected image block") }
        if case .video(let u, let fmt, let poster, _, let caption) = detail.blocks[3].kind {
            XCTAssertEqual(u, "https://cdn.example.com/v1.m3u8")
            XCTAssertEqual(fmt, "hls")
            XCTAssertNotNil(poster)
            XCTAssertEqual(caption, "视频1")
        } else { XCTFail("expected video block") }

        let listDet = try await prov.detail(HGSeries(source: .plugin("com.test.blocks"), seriesId: "col1", title: "专题合集", cover: ""))
        XCTAssertEqual(listDet.nestedItems.map(\.seriesId), ["p1", "p2"])
    }

    func testSuggestedWildcardRules() {
        XCTAssertEqual(DomainRule.suggestedWildcard(for: "911bl2026.xyz"), "*.911bl2026.xyz")
        XCTAssertEqual(DomainRule.suggestedWildcard(for: "api.911bl2026.xyz"), "*.911bl2026.xyz")
        XCTAssertEqual(DomainRule.suggestedWildcard(for: "img.sub.example.com.cn"), "*.example.com.cn")
        XCTAssertNil(DomainRule.suggestedWildcard(for: "demo.pages.dev"), "multi-tenant suffix must not suggest *.pages.dev")
        XCTAssertEqual(DomainRule.suggestedWildcard(for: "api.demo.pages.dev"), "*.demo.pages.dev")
        XCTAssertNil(DomainRule.suggestedWildcard(for: "127.0.0.1"))
    }

    @MainActor
    func testDynamicDomainAuthorizationPromptAndCooldown() async throws {
        PluginFixtures.responder = { req in
            PluginFixtures.Reply(body: Data("ok:\(req.url?.host ?? "")".utf8))
        }
        NetGuard.resolverOverride = { h in
            h.hasPrefix("lan.") ? ["192.168.1.20"] : ["93.184.216.34"]
        }
        var prompts: [(String, String, String?)] = []
        PluginDomainAuthorizer.testHandler = { pluginID, host, wild in
            prompts.append((pluginID, host, wild))
            if host.hasSuffix("mirror2026.xyz") { return .allowWildcard }
            return .deny
        }

        let srcCode = """
        export default {
          async home() { return { items: [] }; },
          async detail() { return {}; },
          async play() { return { streams: [] }; }
        };
        """
        let manifestObj: [String: Any] = [
            "schema": 1, "id": "com.test.dynauth", "name": "DynAuthTest", "version": "1.0.0",
            "author": ["name": "t"], "type": "video", "adult": false, "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": ["http": ["seed.example.com"]],
            "capabilities": ["home", "detail", "play"],
        ]
        let bundleData = try JSONSerialization.data(withJSONObject: ["manifest": manifestObj, "files": ["main.js": srcCode]])
        let pending = try PluginInstaller.prepare(bundle: bundleData, origin: "test")
        try PluginStore.shared.commit(pending)
        defer { PluginStore.shared.uninstall("com.test.dynauth") }

        let inst = try await PluginRuntime.instance("com.test.dynauth")

        // 1. Passive host.http.allowed() must NOT trigger authorization prompt.
        let passiveAllowed = try await inst.evalForTest("host.http.allowed('https://api.mirror2026.xyz/list')")
        XCTAssertEqual(passiveAllowed as? Bool, false)
        XCTAssertTrue(prompts.isEmpty)

        // 2. First request to undeclared domain prompts once, persists *.mirror2026.xyz, and succeeds in-flight.
        let firstBody = try await inst.evalForTest("(async () => (await host.http.get('https://api.mirror2026.xyz/list')).body)()")
        XCTAssertEqual(firstBody as? String, "ok:api.mirror2026.xyz")
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(prompts.first?.1, "api.mirror2026.xyz")
        XCTAssertEqual(prompts.first?.2, "*.mirror2026.xyz")
        XCTAssertEqual(PluginStore.shared.plugin("com.test.dynauth")?.extraDomains, ["*.mirror2026.xyz"])

        // 3. Sibling subdomain is now covered without a second prompt, and http.allowed() reflects it immediately.
        let siblingBody = try await inst.evalForTest("(async () => (await host.http.get('https://img.mirror2026.xyz/cover.jpg')).body)()")
        XCTAssertEqual(siblingBody as? String, "ok:img.mirror2026.xyz")
        XCTAssertEqual(prompts.count, 1)
        let activeAllowed = try await inst.evalForTest("host.http.allowed('https://cdn.mirror2026.xyz/x')")
        XCTAssertEqual(activeAllowed as? Bool, true)

        // 4. Denied domain throws E_PERMISSION and caches denial during cooldown so repeated calls don't spam prompts.
        await expectCode("E_PERMISSION") {
            try await inst.evalForTest("(async () => (await host.http.get('https://blocked-mirror.org/a')).body)()")
        }
        XCTAssertEqual(prompts.count, 2)
        await expectCode("E_PERMISSION") {
            try await inst.evalForTest("(async () => (await host.http.get('https://blocked-mirror.org/b')).body)()")
        }
        XCTAssertEqual(prompts.count, 2, "denied host must not re-prompt during cooldown")

        // 5. IP literals must never invoke prompt handler.
        await expectCode("E_PERMISSION") {
            try await inst.evalForTest("(async () => (await host.http.get('https://127.0.0.1/')).body)()")
        }
        XCTAssertEqual(prompts.count, 2)
    }

    func testPlaybackStreamURLAllowsPublicIPBlocksPrivate() {
        let old = NetGuard.resolverOverride
        NetGuard.resolverOverride = { h in h == "lan.example.com" ? ["192.168.1.5"] : ["93.184.216.34"] }
        defer { NetGuard.resolverOverride = old }

        // Public HTTPS-443 CDN nodes (both domain and public unicast IPv4 with valid IP TLS cert) are allowed.
        XCTAssertTrue(JSVideoProvider.isAllowedPlaybackStreamURL("https://110.42.52.12/doapi/m3u8/demo.m3u8"))
        XCTAssertTrue(JSVideoProvider.isAllowedPlaybackStreamURL("https://lf1.wikjdd.cn/runtime/abc/index.m3u8"))

        // Private / loopback / link-local / CGNAT / ULA / non-HTTPS / non-443 / credential URLs remain blocked.
        for bad in [
            "http://110.42.52.12/doapi/m3u8/demo.m3u8",
            "https://110.42.52.12:8443/doapi/m3u8/demo.m3u8",
            "https://u:p@110.42.52.12/doapi/m3u8/demo.m3u8",
            "https://127.0.0.1/stream.m3u8",
            "https://10.0.0.5/stream.m3u8",
            "https://172.16.0.1/stream.m3u8",
            "https://192.168.1.10/stream.m3u8",
            "https://169.254.169.254/latest/meta-data",
            "https://100.64.0.1/stream.m3u8",
            "https://[::1]/stream.m3u8",
            "https://[fc00::1]/stream.m3u8",
            "https://lan.example.com/stream.m3u8"
        ] {
            XCTAssertFalse(JSVideoProvider.isAllowedPlaybackStreamURL(bad), "expected blocked: \(bad)")
        }
    }

    @MainActor
    func testDetailListModePaginationAndRaisedCap() async throws {
        let srcCode = """
        export default {
          async home() { return { items: [] }; },
          async detail({ id, page = 1, cursor }) {
            if (id === 'loop') {
              return {
                title: '死循环防抖',
                mode: 'list',
                hasMore: true,
                total: 999,
                items: [{ id: 'same1', title: '重复条目' }]
              };
            }
            if (page === 1) {
              const items = [];
              for (let i = 1; i <= 150; i++) {
                items.push({ id: `w${i}`, title: `作品 ${i}`, cover: 'https://seed.example.com/c.jpg' });
              }
              items.splice(1, 0, { id: 'w1', title: '作品 1 重复' });
              return { title: '标签合集', mode: 'list', total: '281', hasMore: true, nextCursor: 'cur_p2', items };
            }
            return {
              title: '标签合集',
              mode: 'list',
              total: 281,
              hasMore: false,
              items: [
                { id: 'w150', title: '重复跨页' },
                { id: `w151_${cursor || 'none'}`, title: '第二页作品' }
              ]
            };
          },
          async play() { return { streams: [] }; }
        };
        """
        let manifestObj: [String: Any] = [
            "schema": 1, "id": "com.test.listpage", "name": "ListPageTest", "version": "1.0.0",
            "author": ["name": "t"], "type": "video", "adult": false, "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": ["http": ["seed.example.com"]],
            "capabilities": ["home", "detail", "play"],
        ]
        let bundleData = try JSONSerialization.data(withJSONObject: ["manifest": manifestObj, "files": ["main.js": srcCode]])
        let pending = try PluginInstaller.prepare(bundle: bundleData, origin: "test")
        try PluginStore.shared.commit(pending)
        defer {
            Catalog.invalidate(pluginID: "com.test.listpage")
            PluginStore.shared.uninstall("com.test.listpage")
        }

        let series = HGSeries(source: .plugin("com.test.listpage"), seriesId: "col1", title: "标签合集", cover: "")
        let p1 = try await Catalog.detail(series)
        XCTAssertEqual(p1.nestedItems.count, 150, "must exceed old 120 cap and dedupe within page")
        XCTAssertEqual(p1.nestedTotal, 281)
        XCTAssertTrue(p1.nestedHasMore)
        XCTAssertEqual(p1.nestedNextPage, 2)
        XCTAssertEqual(p1.nestedNextCursor, "cur_p2")
        XCTAssertEqual(p1.episodeLabel, "共 281 部作品")

        let p2 = try await Catalog.detailNextPage(series, current: p1)
        XCTAssertEqual(p2.nestedItems.count, 151, "must append only new unique items across pages")
        XCTAssertEqual(p2.nestedItems.last?.seriesId, "w151_cur_p2", "cursor must be forwarded to page 2")
        XCTAssertFalse(p2.nestedHasMore)
        XCTAssertEqual(p2.nestedTotal, 281)

        // Infinite-loop guard: page 2 returning 0 new items forces nestedHasMore = false.
        let loopSeries = HGSeries(source: .plugin("com.test.listpage"), seriesId: "loop", title: "死循环防抖", cover: "")
        let lp1 = try await Catalog.detail(loopSeries)
        XCTAssertTrue(lp1.nestedHasMore)
        let lp2 = try await Catalog.detailNextPage(loopSeries, current: lp1)
        XCTAssertEqual(lp2.nestedItems.count, 1)
        XCTAssertFalse(lp2.nestedHasMore, "zero new items must stop further pagination")
    }

    @MainActor
    func testLivePluginDiscoveryRoutingAndVODExclusion() throws {
        let liveFeedID = "com.test.live.tvfeed"
        let livePlayOnlyID = "com.test.live.playonly"
        let vodID = "com.test.vod.normal"

        func installPlugin(id: String, name: String, type: String, caps: [String], src: String) throws {
            let manifestObj: [String: Any] = [
                "schema": 1, "id": id, "name": name, "version": "1.0.0",
                "author": ["name": "t"], "type": type, "adult": false, "minAppVersion": "1.5",
                "entry": "main.js",
                "permissions": ["http": ["live.example.com"]],
                "capabilities": caps,
            ]
            let bundle = try JSONSerialization.data(withJSONObject: ["manifest": manifestObj, "files": ["main.js": src]])
            let pending = try PluginInstaller.prepare(bundle: bundle, origin: "test")
            PluginRuntime.unload(id)
            try PluginStore.shared.commit(pending)
            PluginStore.shared.setEnabled(id, true)
        }

        try installPlugin(
            id: liveFeedID, name: "测试直播台", type: "live", caps: ["home", "search", "play"],
            src: "export default { async home(){ return { items: [] }; }, async search(){ return { items: [] }; }, async play(){ return { streams: [] }; } };"
        )
        try installPlugin(
            id: livePlayOnlyID, name: "纯解析直播", type: "live", caps: ["play"],
            src: "export default { async play(){ return { streams: [] }; } };"
        )
        try installPlugin(
            id: vodID, name: "普通点播", type: "video", caps: ["home", "search", "detail", "play"],
            src: "export default { async home(){ return { items: [] }; }, async search(){ return { items: [] }; }, async detail(){ return {}; }, async play(){ return { streams: [] }; } };"
        )
        defer {
            PluginStore.shared.uninstall(liveFeedID)
            PluginStore.shared.uninstall(livePlayOnlyID)
            PluginStore.shared.uninstall(vodID)
        }

        let liveFeedSource = DramaSource.plugin(liveFeedID)
        let livePlayOnlySource = DramaSource.plugin(livePlayOnlyID)
        let vodSource = DramaSource.plugin(vodID)

        // 1. Discovery: enabled live plugins appear in videoSources() / videoPlugins().
        let allVideoSources = PluginStore.videoSources()
        XCTAssertTrue(allVideoSources.contains(liveFeedSource))
        XCTAssertTrue(allVideoSources.contains(livePlayOnlySource))
        XCTAssertTrue(allVideoSources.contains(vodSource))

        let allVideoPlugins = PluginStore.videoPlugins()
        XCTAssertTrue(allVideoPlugins.contains { $0.id == liveFeedID })
        XCTAssertTrue(allVideoPlugins.contains { $0.id == livePlayOnlyID })
        XCTAssertTrue(PluginStore.videoPlugins(capability: "search").contains { $0.id == liveFeedID })
        XCTAssertFalse(PluginStore.videoPlugins(capability: "search").contains { $0.id == livePlayOnlyID })

        // 2. Recognition & landscape/live metadata.
        XCTAssertTrue(liveFeedSource.isLivePlugin)
        XCTAssertTrue(liveFeedSource.isLongVideo, "live TV streams should default to landscape layout")
        XCTAssertEqual(liveFeedSource.streamSectionTitle, "直播线路")
        XCTAssertEqual(BufferSettings.budget(for: liveFeedSource), 0, "live streams must not enable VOD byte pre-buffering")
        XCTAssertEqual(HomeSource.site(liveFeedSource).categoryTag, "直播")
        XCTAssertFalse(vodSource.isLivePlugin)

        // 3. Home & Search respect live capabilities.
        let homeSources = HomeSource.defaultAll
        XCTAssertTrue(homeSources.contains(.site(liveFeedSource)), "home-capable live plugin should appear on Home")
        XCTAssertFalse(homeSources.contains(.site(livePlayOnlySource)), "play-only live plugin without home/category should stay off Home")
        XCTAssertTrue(SourceGate.shared.searchSources.contains(liveFeedSource))
        XCTAssertFalse(SourceGate.shared.searchSources.contains(livePlayOnlySource))

        // 4. VOD-only helpers exclude live plugins (used by 换源).
        let vodPluginIDs = Set(PluginStore.vodPlugins().map(\.id))
        XCTAssertTrue(vodPluginIDs.contains(vodID))
        XCTAssertFalse(vodPluginIDs.contains(liveFeedID))
        XCTAssertFalse(vodPluginIDs.contains(livePlayOnlyID))
        XCTAssertTrue(PluginStore.vodSources().contains(vodSource))
        XCTAssertFalse(PluginStore.vodSources().contains(liveFeedSource))
        XCTAssertTrue(SourceGate.shared.vodSwitchSources.contains(vodSource))
        XCTAssertFalse(SourceGate.shared.vodSwitchSources.contains(liveFeedSource))
        XCTAssertFalse(SourceGate.shared.vodSwitchSources.contains(livePlayOnlySource))
    }

    @MainActor
    func testLivePluginDetailSynthesisAndFullDetail() async throws {
        NetGuard.resolverOverride = { _ in ["93.184.216.34"] }

        // Case B: detail-less live plugin (home + play only).
        let directID = "com.test.live.direct"
        let directSrc = """
        export default {
          async home() {
            return { items: [{ id: 'cctv1', title: 'CCTV-1 综合', remarks: '央视' }] };
          },
          async play({ episodeId, id }) {
            return {
              streams: [
                { name: '主线路', url: `https://live.example.com/${episodeId || id}.m3u8`, format: 'hls' }
              ]
            };
          }
        };
        """
        let directManifest: [String: Any] = [
            "schema": 1, "id": directID, "name": "免详情直播", "version": "1.0.0",
            "author": ["name": "t"], "type": "live", "adult": false, "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": ["http": ["live.example.com"]],
            "capabilities": ["home", "play"],
        ]
        let directBundle = try JSONSerialization.data(withJSONObject: ["manifest": directManifest, "files": ["main.js": directSrc]])
        try PluginStore.shared.commit(try PluginInstaller.prepare(bundle: directBundle, origin: "test"))
        defer {
            Catalog.invalidate(pluginID: directID)
            PluginStore.shared.uninstall(directID)
        }

        let directSource = DramaSource.plugin(directID)
        XCTAssertTrue(directSource.prefersDirectLivePlay)
        let directProv = JSVideoProvider(source: directSource)
        let directSeries = HGSeries(source: directSource, seriesId: "cctv1", title: "CCTV-1 综合", cover: "", subtitle: "央视")
        let synthDetail = try await directProv.detail(directSeries)
        XCTAssertTrue(synthDetail.isLive)
        XCTAssertEqual(synthDetail.episodeLabel, "直播")
        XCTAssertEqual(synthDetail.episodes.count, 1)
        XCTAssertEqual(synthDetail.episodes[0].vid, "cctv1")
        XCTAssertEqual(synthDetail.episodes[0].title, "CCTV-1 综合")
        XCTAssertEqual(synthDetail.episodes[0].page, "央视")

        let directResolved = try await directProv.resolve(directSeries, synthDetail.episodes[0])
        XCTAssertEqual(directResolved.streams.first?.url, "https://live.example.com/cctv1.m3u8")
        XCTAssertEqual(directResolved.streams.first?.kind, .hls)

        // Case A + error/empty fallbacks: full-detail live plugin (home + detail + play).
        let fullID = "com.test.live.full"
        let fullSrc = """
        export default {
          async home() { return { items: [] }; },
          async detail({ id }) {
            if (id === 'broken') throw host.error('E_PARSE', 'detail unavailable');
            if (id === 'empty') return { title: '空线路频道', lines: [] };
            return {
              title: '央视频道合集',
              lines: [
                { name: '主线', episodes: [{ id: 'ch1', name: 'CCTV-1' }, { id: 'ch2', name: 'CCTV-2' }] },
                { name: '备线', episodes: [{ id: 'ch1_b', name: 'CCTV-1 备用' }, { id: 'ch2_b', name: 'CCTV-2 备用' }] }
              ]
            };
          },
          async play({ episodeId }) {
            if (episodeId === 'flv_ch') {
              return { streams: [{ name: 'FLV流', url: 'https://live.example.com/live/room', format: 'flv' }] };
            }
            return { streams: [{ name: 'HLS流', url: `https://live.example.com/${episodeId}.m3u8`, format: 'hls' }] };
          }
        };
        """
        let fullManifest: [String: Any] = [
            "schema": 1, "id": fullID, "name": "完整直播", "version": "1.0.0",
            "author": ["name": "t"], "type": "live", "adult": false, "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": ["http": ["live.example.com"]],
            "capabilities": ["home", "detail", "play"],
        ]
        let fullBundle = try JSONSerialization.data(withJSONObject: ["manifest": fullManifest, "files": ["main.js": fullSrc]])
        try PluginStore.shared.commit(try PluginInstaller.prepare(bundle: fullBundle, origin: "test"))
        defer {
            Catalog.invalidate(pluginID: fullID)
            PluginStore.shared.uninstall(fullID)
        }

        let fullSource = DramaSource.plugin(fullID)
        XCTAssertFalse(fullSource.prefersDirectLivePlay)
        let fullProv = JSVideoProvider(source: fullSource)

        // Multi-channel / multi-line full detail.
        let bouquet = try await fullProv.detail(HGSeries(source: fullSource, seriesId: "bouquet", title: "央视", cover: ""))
        XCTAssertTrue(bouquet.isLive)
        XCTAssertEqual(bouquet.lines.count, 2)
        XCTAssertEqual(bouquet.episodes.map(\.vid), ["ch1", "ch2"])
        XCTAssertEqual(bouquet.episodeLabel, "共2个频道")

        // Empty lines fallback synthesizes playable episode.
        let emptyDet = try await fullProv.detail(HGSeries(source: fullSource, seriesId: "empty", title: "占位台", cover: ""))
        XCTAssertTrue(emptyDet.isLive)
        XCTAssertEqual(emptyDet.episodes.count, 1)
        XCTAssertEqual(emptyDet.episodes[0].vid, "empty")
        XCTAssertEqual(emptyDet.episodes[0].title, "空线路频道")

        // Throwing detail() fallback synthesizes playable episode instead of failing.
        let brokenDet = try await fullProv.detail(HGSeries(source: fullSource, seriesId: "broken", title: "容错台", cover: ""))
        XCTAssertTrue(brokenDet.isLive)
        XCTAssertEqual(brokenDet.episodes.count, 1)
        XCTAssertEqual(brokenDet.episodes[0].vid, "broken")
        XCTAssertEqual(brokenDet.episodes[0].title, "容错台")

        // FLV live stream retains FFmpeg container hint instead of being forced to video/mp4.
        let flvResolved = try await fullProv.resolve(
            HGSeries(source: fullSource, seriesId: "flv_ch", title: "FLV台", cover: ""),
            HGEpisode(ep: 1, vid: "flv_ch", duration: 0, title: "FLV台")
        )
        let flvStream = try XCTUnwrap(flvResolved.streams.first)
        XCTAssertEqual(flvStream.format, "video/x-flv")
        XCTAssertEqual(MediaContainer.of(URL(string: flvStream.url)!, stream: flvStream), .ffmpeg)
    }

    // MARK: Cloudflare visible verification

    func testPluginCFRequiredErrorProducesVerifyTarget() throws {
        let pluginID = "com.test.cfplugin"
        let url = URL(string: "https://example.com/list?page=1&sort=new")!
        let encoded = PluginCF.encodeRequiredTarget(pluginID: pluginID, url: url)
        let err: Error = PluginError.runtime(code: "E_CF_REQUIRED", message: encoded)

        let target = try XCTUnwrap(err.verifyTarget)
        XCTAssertEqual(target.source, .plugin(pluginID))
        XCTAssertEqual(target.url, url.absoluteString)
        XCTAssertEqual(err.localizedDescription, "站点需要 Cloudflare 验证。点「去验证」完成一次后重试。")

        // Malformed or non-CF errors must not produce a verifyTarget.
        XCTAssertNil(PluginError.runtime(code: "E_CF_REQUIRED", message: "https://example.com/no-id").verifyTarget)
        XCTAssertNil(PluginError.runtime(code: "E_CF_REQUIRED", message: "|https://example.com/").verifyTarget)
        XCTAssertNil(PluginError.runtime(code: "E_CF_REQUIRED", message: "\(pluginID)|javascript:alert(1)").verifyTarget)
        XCTAssertNil(PluginError.runtime(code: "E_NETWORK", message: encoded).verifyTarget)
    }

    func testPluginCFVisibleVerificationFlowAndRetry() async throws {
        let verifiedUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Verified/1.0"
        let challengeBody = Data("<html><head><title>请稍候…</title></head><body><script>window._cf_chl_opt={cvId:'3'}</script></body></html>".utf8)
        let challengeHeaders = ["content-type": "text/html; charset=utf-8", "server": "cloudflare", "cf-mitigated": "challenge"]
        var seenRequests: [URLRequest] = []

        PluginFixtures.responder = { req in
            seenRequests.append(req)
            let cookie = req.value(forHTTPHeaderField: "Cookie") ?? ""
            let ua = req.value(forHTTPHeaderField: "User-Agent") ?? ""
            if cookie.contains("cf_clearance=passed-token") && ua == verifiedUA {
                return PluginFixtures.Reply(status: 200, headers: ["content-type": "text/html; charset=utf-8"], body: Data("ok:\(req.url?.host ?? "")".utf8))
            }
            return PluginFixtures.Reply(status: 403, headers: challengeHeaders, body: challengeBody)
        }

        var verifyCalls: [(String, String)] = []
        var shouldApprove = true
        PluginVerifyHost.testHandler = { ctx, url in
            verifyCalls.append((ctx.id, url.absoluteString))
            guard shouldApprove else { return false }
            if let host = url.host,
               let cookie = HTTPCookie(properties: [
                   .domain: "." + host,
                   .path: "/",
                   .name: "cf_clearance",
                   .value: "passed-token",
                   .secure: "TRUE",
                   .expires: Date().addingTimeInterval(3600),
               ]) {
                ctx.net.jar.add([cookie])
            }
            ctx.learnedUA = verifiedUA
            return true
        }

        // 1. Plugin WITH permissions.cloudflare: true triggers visible verification and retries with learned UA + cookie.
        let withCFManifest = try PluginManifest.decode(try JSONSerialization.data(withJSONObject: [
            "schema": 1, "id": "com.test.cf.yes", "name": "CFYes", "version": "1.0.0",
            "author": ["name": "t"], "type": "comic", "adult": false, "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": ["http": ["cf.example.com"], "cloudflare": true],
            "capabilities": ["detail", "pages"],
        ]))
        let pYes = try instance(manifest: withCFManifest)
        defer { pYes.shutdown() }
        let yesBody = try await pYes.evalForTest("(async () => (await host.http.get('https://cf.example.com/feed')).body)()")
        XCTAssertEqual(yesBody as? String, "ok:cf.example.com")
        XCTAssertEqual(verifyCalls.count, 1)
        XCTAssertEqual(verifyCalls[0].0, "com.test.cf.yes")
        XCTAssertEqual(verifyCalls[0].1, "https://cf.example.com/feed")
        XCTAssertEqual(seenRequests.last?.value(forHTTPHeaderField: "User-Agent"), verifiedUA)
        XCTAssertTrue(seenRequests.last?.value(forHTTPHeaderField: "Cookie")?.contains("cf_clearance=passed-token") == true)

        // 2. Plugin WITHOUT permissions.cloudflare (omitted) STILL gets visible user verification on authorized httpDomains.
        let withoutCFManifest = Self.manifest(id: "com.test.cf.omitted", http: ["nocf.example.com"])
        XCTAssertFalse(withoutCFManifest.allowsCF)
        let pOmitted = try instance(manifest: withoutCFManifest)
        defer { pOmitted.shutdown() }
        let omittedBody = try await pOmitted.evalForTest("(async () => (await host.http.get('https://nocf.example.com/list')).body)()")
        XCTAssertEqual(omittedBody as? String, "ok:nocf.example.com")
        XCTAssertEqual(verifyCalls.count, 2)
        XCTAssertEqual(verifyCalls[1].0, "com.test.cf.omitted")

        // 3. Explicit cloudflare: "off" skips verification and returns the raw challenge response.
        let offManifest = Self.manifest(id: "com.test.cf.off", http: ["off.example.com"])
        let pOff = try instance(manifest: offManifest)
        defer { pOff.shutdown() }
        let offStatus = try await pOff.evalForTest("(async () => (await host.http.get('https://off.example.com/raw', { cloudflare: 'off' })).status)()")
        XCTAssertEqual(offStatus as? Int, 403)
        XCTAssertEqual(verifyCalls.count, 2, "cloudflare:'off' must not invoke PluginVerifyHost")

        // 4. Cancelled verification throws E_CF_REQUIRED with valid verifyTarget, activates cooldown, and clearCooldown resets it.
        shouldApprove = false
        let cancelID = "com.test.cf.cancel"
        let pCancel = try instance(manifest: Self.manifest(id: cancelID, http: ["cancel.example.com"]))
        defer { pCancel.shutdown() }
        do {
            _ = try await pCancel.evalForTest("(async () => (await host.http.get('https://cancel.example.com/home')).body)()")
            XCTFail("expected E_CF_REQUIRED")
        } catch {
            XCTAssertEqual(code(error), "E_CF_REQUIRED")
            let target = try XCTUnwrap(error.verifyTarget)
            XCTAssertEqual(target.source, .plugin(cancelID))
            XCTAssertEqual(target.url, "https://cancel.example.com/home")
        }
        XCTAssertEqual(verifyCalls.count, 3)

        // Immediate retry hits 15s cancel cooldown without re-opening the verification UI.
        await expectCode("E_CF_REQUIRED") {
            try await pCancel.evalForTest("(async () => (await host.http.get('https://cancel.example.com/home')).body)()")
        }
        XCTAssertEqual(verifyCalls.count, 3, "cancel cooldown must prevent immediate popup storm")

        // Clearing cooldown (e.g. user taps 重试 / 去验证) allows prompting again and succeeding.
        await MainActor.run { PluginVerifyHost.shared.clearCooldown(for: cancelID) }
        shouldApprove = true
        let recovered = try await pCancel.evalForTest("(async () => (await host.http.get('https://cancel.example.com/home')).body)()")
        XCTAssertEqual(recovered as? String, "ok:cancel.example.com")
        XCTAssertEqual(verifyCalls.count, 4)
    }

    func testPluginCFFilterAllowedCookiesUnpartitionsAndScopes() throws {
        var partitionedProps: [HTTPCookiePropertyKey: Any] = [
            .domain: ".example.com",
            .path: "/",
            .name: "cf_clearance",
            .value: "chip-token",
            .secure: "TRUE",
            .expires: Date().addingTimeInterval(3600),
        ]
        partitionedProps[HTTPCookiePropertyKey("StoragePartition")] = "https://www.example.com"
        let apexClearance = try XCTUnwrap(HTTPCookie(properties: partitionedProps))
        let exactHostCookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "www.example.com", .path: "/", .name: "sid", .value: "1",
        ]))
        let thirdPartyCookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: ".evil.test", .path: "/", .name: "track", .value: "bad",
        ]))
        let cfHostCookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: ".cloudflare.com", .path: "/", .name: "__cf_bm", .value: "x",
        ]))
        let filtered = PluginCF.filterAllowedCookies(
            [apexClearance, exactHostCookie, thirdPartyCookie, cfHostCookie],
            domains: ["www.example.com"]
        )
        XCTAssertEqual(Set(filtered.map(\.name)), ["cf_clearance", "sid"])
        let clearance = try XCTUnwrap(filtered.first { $0.name == "cf_clearance" })
        XCTAssertNil(clearance.properties?[HTTPCookiePropertyKey("StoragePartition")])
    }

    @MainActor
    func testPlayResultParsesTopLevelAndPerStreamSubtitlesWithSSRFGuard() async throws {
        let id = "com.test.play.subtitles"
        let src = """
        export default {
          async home() { return { items: [] }; },
          async detail({ id }) { return { title: 'Test', lines: [{ name: '主线', episodes: [{ id: 'ep1', name: '第1集' }] }] }; },
          async play({ episodeId }) {
            return {
              streams: [
                {
                  name: '1080P',
                  url: 'https://110.42.52.12/video/1080.m3u8',
                  format: 'hls',
                  headers: { Referer: 'https://110.42.52.12/' },
                  subtitles: [
                    { url: 'https://110.42.52.12/subs/en.srt', lang: 'en', format: 'srt' },
                    { url: 'https://110.42.52.12/subs/zh.vtt', lang: 'zh', name: '流内中文字幕', format: 'vtt' }
                  ]
                },
                {
                  name: '720P',
                  url: 'https://110.42.52.12/video/720.m3u8',
                  format: 'hls'
                }
              ],
              subtitles: [
                { url: 'https://110.42.52.12/subs/zh.vtt', lang: 'zh', format: 'vtt' },
                { url: 'https://110.42.52.12/subs/ja.ass', lang: 'ja', headers: { Referer: 'https://110.42.52.12/sub' } },
                { url: 'http://110.42.52.12/subs/insecure.vtt', lang: 'zh', format: 'vtt' },
                { url: 'https://127.0.0.1/subs/loopback.vtt', lang: 'zh', format: 'vtt' },
                { url: 'https://10.0.0.5/subs/private.vtt', lang: 'zh', format: 'vtt' }
              ]
            };
          }
        };
        """
        let manifest: [String: Any] = [
            "schema": 1, "id": id, "name": "字幕测试", "version": "1.0.0",
            "author": ["name": "t"], "type": "video", "adult": false, "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": ["http": ["example.com"]],
            "capabilities": ["home", "detail", "play"],
        ]
        let bundle = try JSONSerialization.data(withJSONObject: ["manifest": manifest, "files": ["main.js": src]])
        try PluginStore.shared.commit(try PluginInstaller.prepare(bundle: bundle, origin: "test"))
        defer {
            Catalog.invalidate(pluginID: id)
            PluginStore.shared.uninstall(id)
            PluginRuntime.unload(id)
        }

        let prov = JSVideoProvider(source: .plugin(id))
        let series = HGSeries(source: .plugin(id), seriesId: "s1", title: "Test", cover: "")
        let resolved = try await prov.resolve(series, HGEpisode(ep: 1, vid: "ep1", duration: 0, title: "第1集"))
        XCTAssertEqual(resolved.streams.count, 2)

        // First stream merges per-stream + top-level subtitles and deduplicates by URL (per-stream wins).
        let s1080 = resolved.streams[0]
        XCTAssertEqual(s1080.subtitles.map(\.url), [
            "https://110.42.52.12/subs/en.srt",
            "https://110.42.52.12/subs/zh.vtt",
            "https://110.42.52.12/subs/ja.ass",
        ])
        XCTAssertEqual(s1080.subtitles[0].name, "English (SRT)")
        XCTAssertEqual(s1080.subtitles[1].name, "流内中文字幕")
        XCTAssertEqual(s1080.subtitles[2].name, "日本語 (ASS)")
        XCTAssertEqual(s1080.subtitles[2].format, "ass")
        XCTAssertEqual(s1080.subtitles[2].headers["Referer"], "https://110.42.52.12/sub")

        // Second stream (no per-stream subtitles) still inherits valid top-level subtitles; blocked URLs are dropped.
        let s720 = resolved.streams[1]
        XCTAssertEqual(s720.subtitles.map(\.url), [
            "https://110.42.52.12/subs/zh.vtt",
            "https://110.42.52.12/subs/ja.ass",
        ])
        XCTAssertEqual(s720.subtitles[0].name, "简体中文 (VTT)")
        XCTAssertEqual(s720.subtitles[0].language, "zh")
        XCTAssertEqual(s720.subtitles[0].format, "vtt")
    }

    func testPrepareLocalFilesBatchMixedAndDedup() throws {
        func makeBundle(id: String, name: String, version: String) throws -> Data {
            let manifest: [String: Any] = [
                "schema": 1, "id": id, "name": name, "version": version,
                "author": ["name": "t"], "type": "video", "adult": false, "minAppVersion": "1.5",
                "entry": "main.js",
                "permissions": ["http": ["example.com"]],
                "capabilities": ["home", "detail", "play"],
            ]
            let src = "export default { async home(){ return { items: [] }; }, async detail(){ return {}; }, async play(){ return { streams: [] }; } };"
            return try JSONSerialization.data(withJSONObject: ["manifest": manifest, "files": ["main.js": src]])
        }

        let b1Old = try makeBundle(id: "com.test.batch.a", name: "插件A", version: "1.0.0")
        let b1New = try makeBundle(id: "com.test.batch.a", name: "插件A", version: "1.2.0")
        let b2 = try makeBundle(id: "com.test.batch.b", name: "插件B", version: "1.0.0")
        let m3u = Data("#EXTM3U\n#EXTINF:-1,CCTV-1\nhttps://example.com/live/cctv1.m3u8\n".utf8)
        let backup = Data("{\"magic\":\"\(AppBackup.magicString)\",\"schema\":1,\"exportedAt\":\"2026-12-20T00:00:00Z\"}".utf8)
        let broken = Data("not-json".utf8)

        // Single backup stays .backup
        let singleBackup = PluginInstaller.prepareLocalFiles([.init(name: "backup.json", result: .success(backup))])
        if case .backup(let data) = singleBackup {
            XCTAssertEqual(data, backup)
        } else {
            XCTFail("Expected .backup for single backup file")
        }

        // Single plugin stays .single
        let singlePlugin = PluginInstaller.prepareLocalFiles([.init(name: "a.idjplugin", result: .success(b1Old))])
        if case .single(let p) = singlePlugin {
            XCTAssertEqual(p.manifest.id, "com.test.batch.a")
        } else {
            XCTFail("Expected .single for single plugin file")
        }

        // Multi-file batch: mixes plugins, M3U, duplicate upgrade, backup rejection, invalid JSON, and oversized error
        let batchOutcome = PluginInstaller.prepareLocalFiles([
            .init(name: "a_old.idjplugin", result: .success(b1Old)),
            .init(name: "b.idjplugin", result: .success(b2)),
            .init(name: "a_new.idjplugin", result: .success(b1New)),
            .init(name: "tv.m3u", result: .success(m3u)),
            .init(name: "backup.json", result: .success(backup)),
            .init(name: "bad.idjplugin", result: .success(broken)),
            .init(name: "huge.idjplugin", result: .failure(CocoaError(.fileReadTooLarge))),
        ])
        if case .batch(let items, let failed) = batchOutcome {
            XCTAssertEqual(items.count, 3, "should prepare A(upgraded), B, and M3U")
            XCTAssertEqual(items[0].manifest.id, "com.test.batch.a")
            XCTAssertEqual(items[0].manifest.version, "1.2.0")
            XCTAssertEqual(items[1].manifest.id, "com.test.batch.b")
            XCTAssertEqual(items[2].manifest.name, "tv")
            XCTAssertEqual(failed.count, 4, "should report replaced duplicate, skipped backup, invalid bundle, and oversized file")
            XCTAssertTrue(failed.contains { $0.contains("备份文件请单独导入") })
            XCTAssertTrue(failed.contains { $0.contains("文件过大") })
            XCTAssertTrue(failed.contains { $0.contains("已替换") })
        } else {
            XCTFail("Expected .batch outcome for multi-file selection")
        }
    }

    func testMergeFavoritesRestoreClearedOnManualSync() {
        let localAlive = HGSeries(source: .plugin("com.iduanju.hongguo"), seriesId: "local1", title: "本地新收藏", cover: "")
        let cloudCleared = HGSeries(source: .plugin("com.iduanju.hongguo"), seriesId: "cloud1", title: "红果旧收藏1", cover: "")
        let cloudDeleted = HGSeries(source: .plugin("com.iduanju.hongguo"), seriesId: "cloud2", title: "红果旧收藏2", cover: "")

        let ckLocal = LibraryStore.portableSid(for: localAlive)
        let ckCloud1 = LibraryStore.portableSid(for: cloudCleared)
        let ckCloud2 = LibraryStore.portableSid(for: cloudDeleted)

        let clearTs: Int64 = 1_760_000_000_000
        let localMeta = FavoritesMeta(
            added: [ckLocal: clearTs + 5000],
            deleted: [ckCloud2: clearTs + 1000],
            clearedAt: clearTs
        )
        let incomingMeta = FavoritesMeta(
            added: [ckCloud1: 100, ckCloud2: clearTs - 5000],
            deleted: [:],
            clearedAt: 0
        )

        // Automatic background sync respects clearedAt and per-item tombstones.
        let (autoList, _) = LibraryStore.mergeFavorites(
            localItems: [localAlive],
            localMeta: localMeta,
            incomingItems: [cloudCleared, cloudDeleted],
            incomingMeta: incomingMeta,
            restoreCleared: false
        )
        XCTAssertEqual(autoList.map(\.seriesId), ["local1"])

        // Manual sync (`restoreCleared: true`) restores suppressed cloud favorites while keeping newer local favorite on top.
        let (manualList, manualMeta) = LibraryStore.mergeFavorites(
            localItems: [localAlive],
            localMeta: localMeta,
            incomingItems: [cloudCleared, cloudDeleted],
            incomingMeta: incomingMeta,
            restoreCleared: true
        )
        XCTAssertEqual(manualList.map(\.seriesId), ["local1", "cloud2", "cloud1"])
        XCTAssertNil(manualMeta.deleted[ckCloud2], "restored cloud favorite should clear stale tombstone")
        XCTAssertGreaterThan(manualMeta.added[ckCloud1] ?? 0, clearTs)
        XCTAssertGreaterThan(manualMeta.added[ckCloud2] ?? 0, clearTs)
    }

    @MainActor
    func testTGStoreMoveToTop() {
        let suite = UserDefaults(suiteName: "TGStoreMoveToTopTests-\(UUID().uuidString)")!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tg-move-test-\(UUID().uuidString)", isDirectory: true)
        defer {
            suite.removePersistentDomain(forName: suite.description)
            try? FileManager.default.removeItem(at: tmpDir)
        }
        let store = TGStore(defaults: suite, cacheDir: tmpDir)
        // Clear any presets first
        for c in store.channels { store.remove(c) }
        XCTAssertEqual(store.add("gamma_chan"), "gamma_chan")
        XCTAssertEqual(store.add("beta_chan"), "beta_chan")
        XCTAssertEqual(store.add("alpha_chan"), "alpha_chan")
        XCTAssertEqual(store.channels.map(\.username), ["alpha_chan", "beta_chan", "gamma_chan"])

        store.moveToTop("gamma_chan")
        XCTAssertEqual(store.channels.map(\.username), ["gamma_chan", "alpha_chan", "beta_chan"])
        // Moving already-first channel is a no-op.
        store.moveToTop("gamma_chan")
        XCTAssertEqual(store.channels.map(\.username), ["gamma_chan", "alpha_chan", "beta_chan"])
    }
}
