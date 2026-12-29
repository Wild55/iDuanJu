import XCTest
@testable import STV

/// 同步 v2 的端到端流程：增量上传下载、零 PUT、v1 回退、校验失败、两代回收与仅拉取不写。
@MainActor
final class Sync2FlowTests: XCTestCase {
    private static let prefKey = "stv.synctest.pref"
    private static let tgKey = "stv.tg.channels"

    private var savedTransport: (any WebDAVTransport)?
    private var savedBaseStore: SyncBaseStore?
    private var savedCache: Sync2Cache?
    private var savedConfig: (url: String, user: String, password: String, folder: String, auto: Bool)?
    private var savedPref: Any?
    private var savedTG: Data?

    override func setUp() async throws {
        let sync = WebDAVSync.shared
        savedTransport = sync.transport
        savedBaseStore = sync.baseStore
        savedCache = sync.sync2Cache
        savedConfig = (sync.serverURL, sync.username, sync.password, sync.remoteFolder, sync.autoSync)
        savedPref = UserDefaults.standard.object(forKey: Self.prefKey)
        savedTG = UserDefaults.standard.data(forKey: Self.tgKey)
        sync.serverURL = "https://dav.example.invalid/dav"
        sync.username = "tester"
        sync.password = "secret"
        sync.remoteFolder = "iDuanJu-test"
        sync.baseStore = SyncBaseStore(fileURL: Self.tempURL("sync-base"))
        sync.sync2Cache = Sync2Cache(directory: Self.tempURL("sync2-cache"))
    }

    override func tearDown() async throws {
        let sync = WebDAVSync.shared
        sync.baseStore.remove()
        try? FileManager.default.removeItem(at: sync.sync2Cache.directory)
        if let savedCache { sync.sync2Cache = savedCache }
        if let savedTransport { sync.transport = savedTransport }
        if let savedBaseStore { sync.baseStore = savedBaseStore }
        if let savedConfig {
            (sync.serverURL, sync.username, sync.password, sync.remoteFolder, sync.autoSync) = savedConfig
            sync.saveConfig()
        }
        if let savedPref {
            UserDefaults.standard.set(savedPref, forKey: Self.prefKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.prefKey)
        }
        UserDefaults.standard.set(savedTG, forKey: Self.tgKey)
        TGStore.shared.reloadFromDefaults()
    }

    func testUninstalledPluginCleanupPropagatesAndRejectsStaleCopies() async throws {
        let server = await startedServer()
        let lib = LibraryStore.shared
        lib.flush()
        let keys = ["stv.progress", "stv.progressMeta", "stv.favorites", "stv.favoritesMeta"]
        let saved = keys.map { UserDefaults.standard.data(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
            lib.reloadFromDefaults()
        }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        lib.reloadFromDefaults()
        let pid = "com.example.uninstalled"
        let gone = HGSeries(source: .plugin(pid), seriesId: "42", title: "旧源", cover: "")
        let keep = HGSeries(source: .telegram, seriesId: "channel/2/42", title: "保留", cover: "")
        let sid = LibraryStore.portableSid(for: gone)
        for item in [gone, keep] {
            lib.record(item, index: 0, ep: 1, seconds: 5, duration: 60)
        }
        _ = lib.mergeCloudFavorites([(gone, 1234), (keep, 1234)])
        lib.flush()
        XCTAssertTrue(lib.missingPluginRecords(installed: [pid], protected: []).isEmpty)
        XCTAssertTrue(lib.missingPluginRecords(installed: [], protected: [pid]).isEmpty)
        let first = try XCTUnwrap(lib.missingPluginRecords.first)
        XCTAssertEqual(first.favorites, [gone.id])
        XCTAssertEqual(first.history, [gone.id])
        let stale = try await AppBackup.createBackupData()
        _ = try await WebDAVSync.shared.pushOnly()
        let summary = try await WebDAVSync.shared.pullOnly()
        XCTAssertTrue(summary.contains("收藏 1 部") && summary.contains("历史 1 条"), summary)
        XCTAssertTrue(lib.clearMissingPluginRecords(first))
        XCTAssertFalse(lib.clearMissingPluginRecords(first))
        lib.reloadFromDefaults()
        XCTAssertEqual(lib.allFavorites.map(\.id), [keep.id])
        XCTAssertEqual(Set(lib.progress.keys), [keep.id])
        XCTAssertEqual(lib.progressMeta.clearedAt, 0)
        XCTAssertEqual(lib.favoritesMeta.clearedAt, 0)

        _ = try await WebDAVSync.shared.syncNow()
        _ = try await AppBackup.restore(from: stale)
        _ = try await WebDAVSync.shared.pushOnly()
        let archive = try await server.archive()
        XCTAssertNotNil(archive.portable?.progressMeta?.deleted[sid])
        XCTAssertNotNil(archive.portable?.favoritesMeta?.deleted[sid])
        XCTAssertFalse(archive.portable?.favorites?.contains { $0.sid == sid } ?? true)
        XCTAssertFalse(archive.portable?.progress?.contains { $0.sid == sid } ?? true)
        XCTAssertTrue(lib.missingPluginRecords.isEmpty)
        lib.record(gone, index: 1, ep: 2, seconds: 30, duration: 60)
        lib.flush()
        _ = try await WebDAVSync.shared.syncNow()
        XCTAssertEqual(lib.progress(for: gone)?.episodeNumber, 2)
    }

    func testLargeCleanupDoesNotDropPluginDeletions() {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let deleted = Dictionary(uniqueKeysWithValues: (0..<550).map { ("plugin:com.old:\($0)", now - Int64($0)) })
        let (_, meta) = LibraryStore.mergeFavorites(localItems: [], localMeta: FavoritesMeta(deleted: deleted),
                                                   incomingItems: [], incomingMeta: FavoritesMeta())
        XCTAssertEqual(meta.deleted, deleted)
    }

    // MARK: 增量上传

    func testFirstSyncUploadsSixBlobsThenManifest() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        let manifest = try await server.manifest()
        XCTAssertEqual(manifest.infos?.count, Sync2Segment.allCases.count)
        let blobs = await server.blobPuts()
        XCTAssertEqual(Set(blobs), Set((manifest.infos ?? [:]).values.map { Sync2Manifest.blobPath($0.sha256) }))
        let previousPuts = await server.putCount(for: Sync2Manifest.previousPath)
        XCTAssertEqual(previousPuts, 0, "首次创建没有前一代")
        let condition = await server.lastCondition
        XCTAssertEqual(condition, .ifNoneMatch, "首次创建带 If-None-Match: *")
    }

    func testUnchangedSecondSyncPerformsNoPut() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        await server.resetCounters()
        _ = try await WebDAVSync.shared.syncNow()
        let puts = await server.totalPuts
        let changed = await changedSegments(server)
        XCTAssertEqual(puts, 0, "六段描述符全部相同则本次没有任何 PUT，实际变动段：\(changed)")
    }

    func testTVBoxStateKeepsRemoteBytesOnlyWhenSemanticallyEqual() throws {
        let statePath = "tvbox_store_v2.json"
        var remote = AppBackup.Archive(appVersion: "peer")
        remote.tvboxFiles[statePath] = Data(#"{"active":"repo","repos":[]}"#.utf8).base64EncodedString()
        var local = remote
        local.tvboxFiles[statePath] = Data(#"{"repos":[],"active":"repo"}"#.utf8).base64EncodedString()
        let stable = Sync2Archive.stabilize(local, remote: remote)
        XCTAssertEqual(try Sync2Archive.split(stable)[.tvbox], try Sync2Archive.split(remote)[.tvbox])
        local.tvboxFiles[statePath] = Data(#"{"repos":[],"active":"new-repo"}"#.utf8).base64EncodedString()
        XCTAssertEqual(Sync2Archive.stabilize(local, remote: remote).tvboxFiles, local.tvboxFiles)
    }

    func testMissingCacheSegmentDownloadsOnlyThatSegment() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        let manifest = try await server.manifest()
        let legado = try XCTUnwrap(manifest.infos?[.legado])
        try FileManager.default.removeItem(at: WebDAVSync.shared.sync2Cache.directory.appendingPathComponent(legado.sha256))
        await server.resetCounters()
        _ = try await WebDAVSync.shared.syncNow()
        let gets = await server.getCounts.keys.filter { $0.hasPrefix("sync2/blobs/") }
        XCTAssertEqual(gets, [Sync2Manifest.blobPath(legado.sha256)], "只有缓存缺失的段才下载")
    }

    func testChangedSettingUploadsOnlyPrefsBlob() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        await server.resetCounters()
        UserDefaults.standard.set("changed", forKey: Self.prefKey)
        _ = try await WebDAVSync.shared.syncNow()
        let blobs = await server.blobPuts()
        let manifest = try await server.manifest()
        let prefs = try XCTUnwrap(manifest.infos?[.prefs])
        XCTAssertEqual(blobs, [Sync2Manifest.blobPath(prefs.sha256)], "只上传 prefs 段")
        let manifestPuts = await server.putCount(for: Sync2Manifest.currentPath)
        let previousPuts = await server.putCount(for: Sync2Manifest.previousPath)
        XCTAssertEqual(manifestPuts, 1)
        XCTAssertEqual(previousPuts, 1, "旧当前 manifest 变为前一代")
        let uploaded = try await server.archive()
        let plist = try XCTUnwrap(SyncArchiveDoc.defaultsPlist(uploaded))
        XCTAssertEqual(plist[Self.prefKey] as? String, "changed")
    }

    func testThreeWayMergeStillWorksOverV2() async throws {
        let server = await startedServer()
        UserDefaults.standard.set("v1", forKey: Self.prefKey)
        _ = try await WebDAVSync.shared.syncNow()
        UserDefaults.standard.set("v2", forKey: Self.prefKey)
        _ = try await WebDAVSync.shared.syncNow()
        XCTAssertEqual(UserDefaults.standard.string(forKey: Self.prefKey), "v2", "本机改过的设置不能被云端旧值还原")
        try await server.editDefaults { $0["stv.synctest.peer"] = "from-peer" }
        _ = try await WebDAVSync.shared.syncNow()
        XCTAssertEqual(UserDefaults.standard.string(forKey: "stv.synctest.peer"), "from-peer", "云端改的设置照常拉下来")
        XCTAssertEqual(UserDefaults.standard.string(forKey: Self.prefKey), "v2")
        UserDefaults.standard.removeObject(forKey: "stv.synctest.peer")
    }

    func testUnchangedPushOnlyPerformsNoPut() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        await server.resetCounters()
        _ = try await WebDAVSync.shared.pushOnly()
        let puts = await server.totalPuts
        let changed = await changedSegments(server)
        XCTAssertEqual(puts, 0, "无变化时「仅上传」不做任何 PUT，实际变动段：\(changed)")
    }

    func testPeerAppVersionAndCreatedAtStayStableAcrossRounds() async throws {
        let server = await startedServer()
        var peer = v1Archive(site: "ut-v1-peer")
        peer.appVersion = "android"
        peer.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        await server.seed(WebDAVSync.syncFileName, try AppBackup.encodeArchive(peer))
        _ = try await WebDAVSync.shared.syncNow()
        let first = try await server.archive()
        XCTAssertEqual(first.appVersion, "android", "跨端版本号沿用云端，不被本机覆盖")
        XCTAssertEqual(first.createdAt.timeIntervalSince1970, peer.createdAt.timeIntervalSince1970, accuracy: 0.001)
        await server.resetCounters()
        _ = try await WebDAVSync.shared.syncNow()
        let puts = await server.totalPuts
        let changed = await changedSegments(server)
        XCTAssertEqual(puts, 0, "对端版本号与时间戳不得制造伪变化，实际变动段：\(changed)")
    }

    func testPushOnlyPreservesPeerNativeSections() async throws {
        let server = await startedServer()
        var peer = AppBackup.Archive(appVersion: "android")
        peer.androidPrefsBase64 = Data("android-prefs".utf8).base64EncodedString()
        peer.novelFiles = ["android-books/a/book.json": Data("{}".utf8).base64EncodedString()]
        try await server.store(peer)
        _ = try await WebDAVSync.shared.pushOnly()
        let uploaded = try await server.archive()
        XCTAssertEqual(uploaded.androidPrefsBase64, peer.androidPrefsBase64, "对端原生偏好必须原样保留")
        XCTAssertEqual(uploaded.novelFiles["android-books/a/book.json"], peer.novelFiles["android-books/a/book.json"])
    }

    // MARK: 读取

    func testCacheHitAvoidsBlobDownload() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        await server.resetCounters()
        _ = try await WebDAVSync.shared.syncNow()
        let blobGets = await server.getCounts.keys.filter { $0.hasPrefix("sync2/blobs/") }
        XCTAssertTrue(blobGets.isEmpty, "缓存命中时不再下载 blob")
    }

    func testPullOnlyPerformsNoPut() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        await server.resetCounters()
        _ = try await WebDAVSync.shared.pullOnly()
        let puts = await server.totalPuts
        XCTAssertEqual(puts, 0, "仅拉取模式不执行任何 PUT")
    }

    func testPushOnlyDoesNotDownloadBlobs() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        await server.resetCounters()
        UserDefaults.standard.set("pushed", forKey: Self.prefKey)
        _ = try await WebDAVSync.shared.pushOnly()
        let blobGets = await server.getCounts.keys.filter { $0.hasPrefix("sync2/blobs/") }
        XCTAssertTrue(blobGets.isEmpty, "仅上传不下载段")
        let manifestPuts = await server.putCount(for: Sync2Manifest.currentPath)
        XCTAssertEqual(manifestPuts, 1)
    }

    // MARK: v1 兼容与校验

    func testV1OnlyRemoteIsMergedThenMigratedToV2() async throws {
        let server = await startedServer()
        let remote = v1Archive(site: "ut-v1-a")
        let v1Data = try AppBackup.encodeArchive(remote)
        await server.seed(WebDAVSync.syncFileName, v1Data)
        _ = try await WebDAVSync.shared.syncNow()
        let v1After = await server.raw(WebDAVSync.syncFileName)
        XCTAssertEqual(v1After, v1Data, "v1 文件绝不被修改或删除")
        let migrated = try? await server.manifest()
        XCTAssertNotNil(migrated)
        let merged = try await server.archive()
        XCTAssertTrue(merged.portable?.tgChannels?.contains(where: { $0.username == "ut-v1-a" }) == true, "v1 内容进入 v2")
    }

    func testCorruptManifestDoesNotFallBackToV1() async throws {
        let server = await startedServer()
        await server.seed(WebDAVSync.syncFileName, try AppBackup.encodeArchive(v1Archive(site: "ut-v1-b")))
        await server.seed(Sync2Manifest.currentPath, Data("not a manifest".utf8))
        do {
            _ = try await WebDAVSync.shared.syncNow()
            XCTFail("manifest 损坏必须报错")
        } catch is Sync2Error {
            let attempts = await server.putAttempts
            XCTAssertEqual(attempts, 0, "报错时不得覆盖云端")
        }
    }

    func testCorruptBlobFailsWithoutRestore() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        let manifest = try await server.manifest()
        let prefs = try XCTUnwrap(manifest.infos?[.prefs])
        await server.seed(Sync2Manifest.blobPath(prefs.sha256), Data([0x00, 0x01]))
        try? FileManager.default.removeItem(at: WebDAVSync.shared.sync2Cache.directory)
        do {
            _ = try await WebDAVSync.shared.syncNow()
            XCTFail("段校验失败必须报错")
        } catch is Sync2Error {
            XCTAssertEqual(TGStore.shared.channels.count, savedTGCount, "不得恢复半份归档")
        }
    }

    func testTwoGenerationsDeleteOnlyOrphanBlobs() async throws {
        let server = await startedServer()
        _ = try await WebDAVSync.shared.syncNow()
        let first = try await server.manifest()
        UserDefaults.standard.set("gen2", forKey: Self.prefKey)
        _ = try await WebDAVSync.shared.syncNow()
        UserDefaults.standard.set("gen3", forKey: Self.prefKey)
        _ = try await WebDAVSync.shared.syncNow()
        let orphan = Sync2Manifest.blobPath(try XCTUnwrap(first.infos?[.prefs]).sha256)
        let deleted = await server.deletedPaths
        XCTAssertTrue(deleted.contains(orphan), "前一代独占的段在两代之后被回收")
        let kept = await server.raw(Sync2Manifest.blobPath(try XCTUnwrap(first.infos?[.novels]).sha256))
        XCTAssertNotNil(kept, "仍被当前 manifest 引用的段不得删除")
    }

    // MARK: 工具

    /// 诊断用：当前本机导出与云端 manifest 不一致的段名。
    private func changedSegments(_ server: InMemoryWebDAV) async -> [String] {
        guard let remote = try? await server.manifest().infos else { return ["manifest"] }
        let remoteArch = try? await server.archive()
        guard let data = try? await AppBackup.createBackupData(),
              let localArch = try? AppBackup.decodeArchive(data),
              let segments = try? Sync2Archive.split(Sync2Archive.stabilize(localArch, remote: remoteArch)) else { return ["local"] }
        return Sync2Segment.allCases.filter { segment in
            guard let raw = segments[segment] else { return true }
            return remote[segment]?.sha256 != Sync2Codec.sha256(raw)
        }.map(\.rawValue)
    }

    private var savedTGCount: Int { savedTG.flatMap { try? JSONDecoder().decode([TGChannel].self, from: $0) }?.count ?? 0 }

    private func startedServer() async -> InMemoryWebDAV {
        let server = InMemoryWebDAV()
        WebDAVSync.shared.transport = server
        return server
    }

    private func v1Archive(site: String) -> AppBackup.Archive {
        var archive = AppBackup.Archive(appVersion: "peer")
        archive.portable = AppBackup.PortableData(
            tgChannels: [AppBackup.PortableData.TGChannelItem(username: site, title: site, isAdult: false)]
        )
        return archive
    }

    private static func tempURL(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    }
}
