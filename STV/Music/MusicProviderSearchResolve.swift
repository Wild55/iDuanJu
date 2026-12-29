import Foundation
import CryptoKit
import CommonCrypto
import Security

struct MusicSearchPageResult: Sendable {
    let tracks: [MusicTrack]
    let hasMore: Bool
    let queriedSources: Int
}

extension MusicProviderHub {
    // MARK: - Multi-Source Search (聚合搜歌)

    static func interleaveSearchBuckets(_ buckets: [[MusicTrack]]) -> [MusicTrack] {
        var merged: [MusicTrack] = []
        var seen = Set<String>()
        let maxLen = buckets.map(\.count).max() ?? 0
        for i in 0..<maxLen {
            for b in buckets where i < b.count {
                let t = b[i]
                if seen.insert(t.id).inserted { merged.append(t) }
            }
        }
        return merged
    }

    static func mergeSearchPage(
        existing: [MusicTrack],
        incoming: [MusicTrack],
        incomingHasMore: Bool
    ) -> (tracks: [MusicTrack], addedCount: Int, hasMore: Bool) {
        var seen = Set(existing.map(\.id))
        var merged = existing
        var added = 0
        for t in incoming where seen.insert(t.id).inserted {
            merged.append(t)
            added += 1
        }
        return (merged, added, incomingHasMore && added > 0)
    }

    func searchPage(
        query: String,
        page: Int = 1,
        limitPerSource: Int = 50,
        enabledSources: [MusicSourceKind],
        nasConfigs: [MusicNASConfig]
    ) async -> MusicSearchPageResult {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            return MusicSearchPageResult(tracks: [], hasMore: false, queriedSources: 0)
        }
        let effectivePage = max(1, page)
        let effectiveLimit = max(1, limitPerSource)
        let musicPlugins = PluginStore.musicPlugins(capability: "search")
        let mfPlugins = MusicFreePluginStore.enabledPluginsSync(capability: "search")
        let enabledNAS = effectivePage == 1 ? nasConfigs.filter(\.enabled) : []
        let queriedSources = musicPlugins.count + mfPlugins.count + enabledNAS.count
        guard queriedSources > 0 else {
            return MusicSearchPageResult(tracks: [], hasMore: false, queriedSources: 0)
        }

        return await withTaskGroup(of: (tracks: [MusicTrack], hasMore: Bool).self) { group in
            for rec in musicPlugins {
                group.addTask {
                    await JSMusicProvider(pluginID: rec.id).searchPage(q, page: effectivePage, limit: effectiveLimit)
                }
            }
            for mf in mfPlugins {
                group.addTask {
                    await MusicFreeRuntime.searchPage(cfg: mf, query: q, page: effectivePage, limit: effectiveLimit)
                }
            }
            for nas in enabledNAS {
                group.addTask {
                    let tracks = await self.searchNAS(config: nas, query: q)
                    return (tracks, false)
                }
            }

            var buckets: [[MusicTrack]] = []
            var anySourceHasMore = false
            for await res in group {
                if !res.tracks.isEmpty { buckets.append(res.tracks) }
                if res.hasMore { anySourceHasMore = true }
            }
            let merged = Self.interleaveSearchBuckets(buckets)
            return MusicSearchPageResult(
                tracks: merged,
                hasMore: anySourceHasMore && !merged.isEmpty,
                queriedSources: queriedSources
            )
        }
    }

    func search(query: String, enabledSources: [MusicSourceKind], nasConfigs: [MusicNASConfig]) async -> [MusicTrack] {
        await searchPage(
            query: query,
            page: 1,
            limitPerSource: 50,
            enabledSources: enabledSources,
            nasConfigs: nasConfigs
        ).tracks
    }

    func searchPlaylists(query: String, limit: Int = 18) async -> [MusicPlaylist] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let musicPlugins = PluginStore.musicPlugins(capability: "searchPlaylists")
        guard !musicPlugins.isEmpty else { return [] }

        return await withTaskGroup(of: [MusicPlaylist].self) { group in
            for rec in musicPlugins {
                group.addTask { await JSMusicProvider(pluginID: rec.id).searchPlaylists(q, page: 1, limit: limit) }
            }
            var buckets: [[MusicPlaylist]] = []
            for await arr in group {
                if !arr.isEmpty { buckets.append(arr) }
            }
            var merged: [MusicPlaylist] = []
            var seen = Set<String>()
            let maxLen = buckets.map(\.count).max() ?? 0
            for i in 0..<maxLen {
                for b in buckets where i < b.count {
                    let pl = b[i]
                    if seen.insert(pl.id).inserted { merged.append(pl) }
                }
            }
            return merged
        }
    }

    func searchNetEase(query: String, limit: Int = 15) async -> [MusicTrack] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://music.163.com/api/search/get/web?s=\(encoded)&type=1&limit=\(limit)") else { return [] }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let res = root["result"] as? [String: Any],
              let songs = res["songs"] as? [[String: Any]] else { return [] }

        return songs.compactMap { s in
            guard let tid = s["id"] else { return nil }
            let sid = String(describing: tid)
            let name = (s["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let arList = s["artists"] as? [[String: Any]] ?? []
            let artists = arList.compactMap { $0["name"] as? String }.joined(separator: " / ")
            let arId = arList.first?["id"].map { String(describing: $0) }
            let al = s["album"] as? [String: Any]
            let album = al?["name"] as? String ?? ""
            let alId = al?["id"].map { String(describing: $0) }
            let pic = Self.httpsURL((al?["artist"] as? [String: Any])?["img1v1Url"] as? String ?? al?["picUrl"] as? String ?? "")
            let dur = (s["duration"] as? Double ?? Double(s["duration"] as? Int ?? 210_000)) / 1000.0
            let fee = s["fee"] as? Int ?? 0
            let ent: MusicEntitlement = (fee == 1 || fee == 4) ? .preview : .full
            return MusicTrack(
                id: "netease:\(sid)",
                source: .netease,
                sourceId: sid,
                title: name,
                artist: artists.isEmpty ? "未知歌手" : artists,
                album: album,
                coverURL: pic,
                durationSec: max(30, dur),
                qualityLabel: ent == .full ? "HQ 320k" : "320k / 自动换源",
                entitlement: ent,
                streamURL: nil,
                streamHeaders: nil,
                pluginId: nil,
                extraHash: nil,
                artistId: arId,
                albumId: alId
            )
        }
    }

    func searchKugou(query: String, limit: Int = 12) async -> [MusicTrack] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "http://mobilecdn.kugou.com/api/v3/search/song?format=json&keyword=\(encoded)&page=1&pagesize=\(limit)") else { return [] }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let d = root["data"] as? [String: Any],
              let info = d["info"] as? [[String: Any]] else { return [] }

        return info.compactMap { s in
            let hash = s["hash"] as? String ?? ""
            let name = (s["songname"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hash.isEmpty, !name.isEmpty else { return nil }
            let singer = s["singername"] as? String ?? "未知歌手"
            let album = s["album_name"] as? String ?? ""
            let dur = Double(s["duration"] as? Int ?? 210)
            return MusicTrack(
                id: "kugou:\(hash)",
                source: .kugou,
                sourceId: hash,
                title: name,
                artist: singer,
                album: album,
                coverURL: "",
                durationSec: max(30, dur),
                qualityLabel: "HQ / 换源",
                entitlement: .full,
                streamURL: nil,
                streamHeaders: nil,
                pluginId: nil,
                extraHash: hash
            )
        }
    }

    func searchQQSmartbox(query: String) async -> [MusicTrack] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?key=\(encoded)&format=json") else { return [] }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let d = root["data"] as? [String: Any],
              let songBox = d["song"] as? [String: Any],
              let items = songBox["itemlist"] as? [[String: Any]] else { return [] }

        return items.compactMap { s in
            let mid = s["mid"] as? String ?? ""
            let name = (s["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mid.isEmpty, !name.isEmpty else { return nil }
            let singer = s["singer"] as? String ?? "未知歌手"
            return MusicTrack(
                id: "qq:\(mid)",
                source: .qq,
                sourceId: mid,
                title: name,
                artist: singer,
                album: "",
                coverURL: "",
                durationSec: 220,
                qualityLabel: "SQ / 换源",
                entitlement: .full,
                streamURL: nil,
                streamHeaders: nil,
                pluginId: nil,
                extraHash: nil
            )
        }
    }

    func searchITunes(query: String, limit: Int = 8) async -> [MusicTrack] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://itunes.apple.com/search?term=\(encoded)&country=TW&entity=song&limit=\(limit)") else { return [] }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["results"] as? [[String: Any]] else { return [] }

        return items.compactMap { s in
            guard let tid = s["trackId"] else { return nil }
            let sid = String(describing: tid)
            let name = (s["trackName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let artist = s["artistName"] as? String ?? "未知歌手"
            let album = s["collectionName"] as? String ?? ""
            let art = (s["artworkUrl100"] as? String ?? "").replacingOccurrences(of: "100x100bb", with: "600x600bb")
            let preview = s["previewUrl"] as? String
            let dur = (s["trackTimeMillis"] as? Double ?? Double(s["trackTimeMillis"] as? Int ?? 210_000)) / 1000.0
            return MusicTrack(
                id: "itunes:\(sid)",
                source: .itunes,
                sourceId: sid,
                title: name,
                artist: artist,
                album: album,
                coverURL: art,
                durationSec: max(30, dur),
                qualityLabel: "AAC 256k 试听",
                entitlement: .preview,
                streamURL: preview,
                streamHeaders: nil,
                pluginId: nil,
                extraHash: nil
            )
        }
    }

    // MARK: - Stream Resolution & Cross-Source Auto Fallback (直连与自动换源)

    struct ResolvedAudio {
        let url: URL
        let headers: [String: String]
        let qualityLabel: String
        let entitlement: MusicEntitlement
        let actualSource: MusicSourceKind
        let isCached: Bool
    }

    func resolveStream(
        for track: MusicTrack,
        cachedFile: URL?,
        cookies: [MusicSourceKind: String],
        enabledSources: [MusicSourceKind],
        nasConfigs: [MusicNASConfig],
        autoFallback: Bool,
        preferredQuality: MusicAudioQuality = .hires
    ) async -> ResolvedAudio? {
        if let cachedFile {
            let ext = cachedFile.pathExtension.lowercased()
            let isCachedLossless = (ext == "flac" || ext == "wav")
            let wantsLossless = (preferredQuality == .hires || preferredQuality == .lossless)
            let isLoggedInOnline: Bool = await MainActor.run {
                if let pid = track.pluginId, !pid.isEmpty {
                    return PluginAccountManager.shared.isLoggedIn(pid)
                }
                return false
            }
            let shouldUpgradeLossyCache = isLoggedInOnline && wantsLossless && !isCachedLossless
            if !shouldUpgradeLossyCache {
                let fileBytes = (try? FileManager.default.attributesOfItem(atPath: cachedFile.path)[.size] as? Int64) ?? 0
                let estKbps = (track.durationSec > 10 && fileBytes > 0) ? Int(Double(fileBytes * 8) / (track.durationSec * 1000.0)) : 0
                let qLabel: String
                if isCachedLossless {
                    qLabel = estKbps >= 1200 ? "Hi-Res 母带 · 离线缓存" : "FLAC 无损 · 离线缓存"
                } else if ext == "mp3" {
                    qLabel = estKbps >= 260 ? "HQ 320k · 离线缓存" : "MP3 · 离线缓存"
                } else if ext == "m4a" || ext == "aac" {
                    qLabel = "AAC · 离线缓存"
                } else {
                    qLabel = "\(track.qualityLabel) · 离线缓存"
                }
                return ResolvedAudio(
                    url: cachedFile,
                    headers: [:],
                    qualityLabel: qLabel,
                    entitlement: .full,
                    actualSource: track.source,
                    isCached: true
                )
            }
        }

        // 1) Direct stream URL already attached (e.g., NAS)
        if let direct = track.streamURL, let u = URL(string: direct) {
            return ResolvedAudio(
                url: u,
                headers: track.streamHeaders ?? [:],
                qualityLabel: track.qualityLabel,
                entitlement: track.entitlement,
                actualSource: track.source,
                isCached: false
            )
        }

        // 2) LX Music custom JS sources (priority mode)
        let (lxSources, preferLX) = await MainActor.run { LXMusicSourceStore.shared.snapshotForResolver() }
        if preferLX, !lxSources.isEmpty,
           let lxResolved = await LXMusicRuntime.resolveAudio(for: track, preferredQuality: preferredQuality, sources: lxSources) {
            return lxResolved
        }

        // 2.5) Primary music plugin resolver (idj1 or MusicFree)
        var primary: ResolvedAudio? = nil
        if let pid = track.pluginId, !pid.isEmpty {
            if pid.hasPrefix("mf:"), let mf = MusicFreePluginStore.pluginSync(forPluginID: pid) {
                primary = await MusicFreeRuntime.resolveAudio(cfg: mf, track: track, preferredQuality: preferredQuality)
            } else {
                primary = await JSMusicProvider(pluginID: pid).play(track: track, quality: preferredQuality)
            }
            if let primary, primary.entitlement == .full {
                return primary
            }
        }

        // Upgrade preview-only or unavailable results via enabled LX Music custom sources
        if !preferLX, !lxSources.isEmpty,
           let lxResolved = await LXMusicRuntime.resolveAudio(for: track, preferredQuality: preferredQuality, sources: lxSources) {
            return lxResolved
        }

        let allowCrossFallback = autoFallback || (primary == nil && (track.pluginId == nil || track.pluginId?.isEmpty == true))
        guard allowCrossFallback else { return primary }

        // 3) Cross-source automatic fallback (personal NAS first -> logged-in music plugins -> other plugins -> primary preview)
        let q = "\(track.title) \(track.primaryArtistName)"
        for nas in nasConfigs where nas.enabled {
            let hits = await searchNAS(config: nas, query: track.title)
            if let best = Self.bestMatch(in: hits, target: track),
               let direct = best.streamURL, let u = URL(string: direct) {
                return ResolvedAudio(
                    url: u,
                    headers: best.streamHeaders ?? [:],
                    qualityLabel: best.qualityLabel,
                    entitlement: .full,
                    actualSource: nas.kind,
                    isCached: false
                )
            }
        }

        let loggedInSet: Set<String> = await MainActor.run {
            Set(PluginStore.musicPlugins(capability: "search").filter { PluginAccountManager.shared.isLoggedIn($0.id) }.map(\.id))
        }
        let orderedPlugins = PluginStore.musicPlugins(capability: "search")
            .filter { $0.id != track.pluginId }
            .sorted { (loggedInSet.contains($0.id) ? 0 : 1) < (loggedInSet.contains($1.id) ? 0 : 1) }

        // Parallel race across remaining idj1 music plugins: return the first `.full` hit and cancel the rest.
        if !orderedPlugins.isEmpty {
            let raced = await withTaskGroup(of: ResolvedAudio?.self, returning: ResolvedAudio?.self) { group in
                for rec in orderedPlugins {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        let prov = JSMusicProvider(pluginID: rec.id)
                        let hits = await prov.search(q, limit: 6)
                        guard !Task.isCancelled, let best = Self.bestMatch(in: hits, target: track) else { return nil }
                        if preferLX, !lxSources.isEmpty,
                           let lxRes = await LXMusicRuntime.resolveAudio(for: best, preferredQuality: preferredQuality, sources: lxSources) {
                            return lxRes
                        }
                        let resolved = await prov.play(track: best, quality: preferredQuality)
                        if let resolved, resolved.entitlement == .full {
                            return resolved
                        }
                        if !preferLX, !lxSources.isEmpty,
                           let lxRes = await LXMusicRuntime.resolveAudio(for: best, preferredQuality: preferredQuality, sources: lxSources) {
                            return lxRes
                        }
                        return resolved
                    }
                }
                var previewFallback: ResolvedAudio?
                for await candidate in group {
                    guard let candidate else { continue }
                    if candidate.entitlement == .full {
                        group.cancelAll()
                        return candidate
                    }
                    if previewFallback == nil { previewFallback = candidate }
                }
                return previewFallback
            }
            if let raced, raced.entitlement == .full {
                return raced
            }
            if let raced, primary == nil {
                primary = raced
            }
        }

        // 4) Cross-MusicFree automatic fallback (parallel race: first `.full` wins and cancels remaining plugins)
        let mfPlugins = MusicFreePluginStore.enabledPluginsSync(capability: "search").filter { $0.pluginID != track.pluginId }
        if !mfPlugins.isEmpty {
            let racedMF = await withTaskGroup(of: ResolvedAudio?.self, returning: ResolvedAudio?.self) { group in
                for mf in mfPlugins {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        let hits = await MusicFreeRuntime.search(cfg: mf, query: q, page: 1, limit: 6)
                        guard !Task.isCancelled, let best = Self.bestMatch(in: hits, target: track) else { return nil }
                        return await MusicFreeRuntime.resolveAudio(cfg: mf, track: best, preferredQuality: preferredQuality)
                    }
                }
                var previewFallback: ResolvedAudio?
                for await candidate in group {
                    guard let candidate else { continue }
                    if candidate.entitlement == .full {
                        group.cancelAll()
                        return candidate
                    }
                    if previewFallback == nil { previewFallback = candidate }
                }
                return previewFallback
            }
            if let racedMF, racedMF.entitlement == .full || primary == nil {
                return racedMF
            }
        }

        return primary
    }

    func findAlternatives(
        for track: MusicTrack,
        cookies: [MusicSourceKind: String],
        enabledSources: [MusicSourceKind],
        nasConfigs: [MusicNASConfig]
    ) async -> [MusicAlternative] {
        let q = "\(track.title) \(track.primaryArtistName)"
        let (lxSources, prefQ) = await MainActor.run {
            (LXMusicSourceStore.shared.snapshotForResolver().sources, MusicStore.shared.settings.preferredQuality)
        }
        let idjPlugins = PluginStore.musicPlugins(capability: "search")
        let mfPlugins = MusicFreePluginStore.enabledPluginsSync(capability: "search")

        let gathered: [MusicAlternative] = await withTaskGroup(of: MusicAlternative?.self) { group in
            // 1) NAS matches
            for nas in nasConfigs where nas.enabled {
                group.addTask {
                    let s0 = Date()
                    let hits = await self.searchNAS(config: nas, query: track.title)
                    guard let m = Self.bestMatch(in: hits, target: track), let u = m.streamURL, !u.isEmpty else { return nil }
                    let ms = Int(Date().timeIntervalSince(s0) * 1000)
                    return MusicAlternative(
                        id: "alt-nas-\(nas.id)-\(m.id)",
                        track: m,
                        latencyMs: max(8, ms),
                        qualityLabel: "NAS 原声 · \(m.qualityLabel)",
                        entitlement: .full,
                        resolvedURL: u,
                        headers: m.streamHeaders,
                        sourceLabel: nas.name.isEmpty ? "个人 NAS" : nas.name
                    )
                }
            }

            // 2) Each enabled LX Music custom source probed individually in parallel
            for cfg in lxSources {
                group.addTask {
                    let s0 = Date()
                    guard let res = await LXMusicRuntime.resolveFromSource(cfg, for: track, preferredQuality: prefQ, requireEnabled: true) else { return nil }
                    let ms = Int(Date().timeIntervalSince(s0) * 1000)
                    return MusicAlternative(
                        id: "alt-lx-\(cfg.id)-\(track.id)",
                        track: track,
                        latencyMs: max(10, ms),
                        qualityLabel: res.qualityLabel,
                        entitlement: res.entitlement,
                        resolvedURL: res.url.absoluteString,
                        headers: res.headers,
                        sourceLabel: "洛雪 · \(cfg.name)",
                        lxSourceId: cfg.id
                    )
                }
            }

            // 3) Installed idj1 music plugins in parallel
            for rec in idjPlugins {
                group.addTask {
                    let s0 = Date()
                    let prov = JSMusicProvider(pluginID: rec.id)
                    let cand: MusicTrack? = (track.pluginId == rec.id) ? track : Self.bestMatch(in: await prov.search(q, limit: 6), target: track)
                    guard let cand else { return nil }
                    let res = await prov.play(track: cand, quality: prefQ)
                    let ms = Int(Date().timeIntervalSince(s0) * 1000)
                    return MusicAlternative(
                        id: "alt-plg-\(rec.id)-\(cand.id)",
                        track: cand,
                        latencyMs: max(15, ms),
                        qualityLabel: res?.qualityLabel ?? "需登录或暂无可用直链",
                        entitlement: res?.entitlement ?? .unavailable,
                        resolvedURL: res?.url.absoluteString,
                        headers: res?.headers,
                        sourceLabel: rec.manifest.name
                    )
                }
            }

            // 4) Enabled MusicFree plugins in parallel
            for mf in mfPlugins {
                group.addTask {
                    let s0 = Date()
                    let cand: MusicTrack? = (track.pluginId == mf.pluginID) ? track : Self.bestMatch(in: await MusicFreeRuntime.search(cfg: mf, query: q, page: 1, limit: 6), target: track)
                    guard let cand,
                          let res = await MusicFreeRuntime.resolveAudio(cfg: mf, track: cand, preferredQuality: prefQ) else { return nil }
                    let ms = Int(Date().timeIntervalSince(s0) * 1000)
                    return MusicAlternative(
                        id: "alt-mf-\(mf.id)-\(cand.id)",
                        track: cand,
                        latencyMs: max(15, ms),
                        qualityLabel: res.qualityLabel,
                        entitlement: res.entitlement,
                        resolvedURL: res.url.absoluteString,
                        headers: res.headers,
                        sourceLabel: "MusicFree · \(mf.name)"
                    )
                }
            }

            var items: [MusicAlternative] = []
            for await item in group {
                if let item { items.append(item) }
            }
            return items
        }

        var seenURLs = Set<String>()
        var out: [MusicAlternative] = []
        for alt in gathered {
            if let u = alt.resolvedURL, !u.isEmpty {
                if seenURLs.insert(u).inserted { out.append(alt) }
            } else {
                out.append(alt)
            }
        }
        return out.sorted { a, b in
            let ra = (a.resolvedURL != nil ? (a.entitlement == .full ? 0 : 1) : 2)
            let rb = (b.resolvedURL != nil ? (b.entitlement == .full ? 0 : 1) : 2)
            if ra != rb { return ra < rb }
            let pa = a.track.source.isNAS ? 0 : (a.lxSourceId != nil ? 1 : 2)
            let pb = b.track.source.isNAS ? 0 : (b.lxSourceId != nil ? 1 : 2)
            if pa != pb { return pa < pb }
            return a.latencyMs < b.latencyMs
        }
    }

    func resolveFallbackStream(
        for track: MusicTrack,
        excludingURL: URL,
        cookies: [MusicSourceKind: String],
        enabledSources: [MusicSourceKind],
        nasConfigs: [MusicNASConfig],
        requireFull: Bool = false
    ) async -> ResolvedAudio? {
        let q = "\(track.title) \(track.primaryArtistName)"
        let (lxSources, prefQ) = await MainActor.run {
            (LXMusicSourceStore.shared.snapshotForResolver().sources, MusicStore.shared.settings.preferredQuality)
        }

        // 1) Personal NAS
        for nas in nasConfigs where nas.enabled {
            let hits = await searchNAS(config: nas, query: track.title)
            if let best = Self.bestMatch(in: hits, target: track),
               let direct = best.streamURL, let u = URL(string: direct), u != excludingURL {
                return ResolvedAudio(url: u, headers: best.streamHeaders ?? [:], qualityLabel: best.qualityLabel, entitlement: .full, actualSource: nas.kind, isCached: false)
            }
        }

        // 2) Remaining enabled LX Music custom sources (skipping excludingURL)
        if !lxSources.isEmpty,
           let lxRes = await LXMusicRuntime.resolveAudio(for: track, preferredQuality: prefQ, sources: lxSources, excludingURL: excludingURL),
           !requireFull || lxRes.entitlement == .full {
            return lxRes
        }

        // 3) Enabled idj1 music plugins (logged-in first)
        let loggedInSet: Set<String> = await MainActor.run {
            Set(PluginStore.musicPlugins(capability: "search").filter { PluginAccountManager.shared.isLoggedIn($0.id) }.map(\.id))
        }
        let orderedPlugins = PluginStore.musicPlugins(capability: "search")
            .sorted { (loggedInSet.contains($0.id) ? 0 : 1) < (loggedInSet.contains($1.id) ? 0 : 1) }
        for rec in orderedPlugins {
            let prov = JSMusicProvider(pluginID: rec.id)
            let cand: MusicTrack? = (track.pluginId == rec.id) ? track : Self.bestMatch(in: await prov.search(q, limit: 5), target: track)
            guard let cand else { continue }
            if let res = await prov.play(track: cand, quality: prefQ),
               res.url != excludingURL,
               !requireFull || res.entitlement == .full {
                return res
            }
            if cand.id != track.id, !lxSources.isEmpty,
               let lxRes = await LXMusicRuntime.resolveAudio(for: cand, preferredQuality: prefQ, sources: lxSources, excludingURL: excludingURL),
               !requireFull || lxRes.entitlement == .full {
                return lxRes
            }
        }

        // 4) Enabled MusicFree plugins
        for mf in MusicFreePluginStore.enabledPluginsSync(capability: "search") {
            let cand: MusicTrack? = (track.pluginId == mf.pluginID) ? track : Self.bestMatch(in: await MusicFreeRuntime.search(cfg: mf, query: q, page: 1, limit: 5), target: track)
            if let cand,
               let res = await MusicFreeRuntime.resolveAudio(cfg: mf, track: cand, preferredQuality: prefQ),
               res.url != excludingURL,
               !requireFull || res.entitlement == .full {
                return res
            }
        }
        return nil
    }

    func resolveSingleSource(
        track: MusicTrack,
        cookies: [MusicSourceKind: String],
        preferredQuality: MusicAudioQuality = .hires
    ) async -> ResolvedAudio? {
        switch track.source {
        case .netease:
            let tiers: [(String, String)] = switch preferredQuality {
            case .hires: [("hires", "flac"), ("lossless", "flac"), ("exhigh", "mp3"), ("standard", "mp3")]
            case .lossless: [("lossless", "flac"), ("exhigh", "mp3"), ("standard", "mp3")]
            case .exhigh: [("exhigh", "mp3"), ("standard", "mp3")]
            case .standard: [("standard", "mp3")]
            }
            // 1) Logged-in NetEase account cookie -> respect chosen quality tier with automatic degradation
            if let cookie = cookies[.netease], !cookie.isEmpty {
                var trialCandidate: ResolvedAudio? = nil
                for (level, enc) in tiers {
                    if let res = await fetchNetEaseEnhance(songId: track.sourceId, level: level, encodeType: enc, cookie: cookie) {
                        if res.entitlement == .full { return res }
                        if trialCandidate == nil { trialCandidate = res }
                    }
                }
                if let trialCandidate { return trialCandidate }
            }
            // 2) Zero-auth NetEase enhance direct HTTPS MP3 (using anonymous visitor cookie when available)
            let anonCookie = await ensureNetEaseAnonCookie()
            let guestLevel = preferredQuality == .standard ? "standard" : "exhigh"
            let enhanceNoCookie = await fetchNetEaseEnhance(songId: track.sourceId, level: guestLevel, encodeType: "mp3", cookie: anonCookie)
            if let enhanceNoCookie, enhanceNoCookie.entitlement == .full {
                return enhanceNoCookie
            }
            // 3) Direct outer HTTPS redirect or official enhance preview
            if let outer = URL(string: "https://music.163.com/song/media/outer/url?id=\(track.sourceId).mp3"),
               let resolved = await resolveRedirectLocation(for: outer),
               !resolved.absoluteString.contains("/404"),
               let https = URL(string: Self.httpsURL(resolved.absoluteString)) {
                return ResolvedAudio(
                    url: https,
                    headers: [:],
                    qualityLabel: "MP3 直连",
                    entitlement: .full,
                    actualSource: .netease,
                    isCached: false
                )
            }
            if let enhanceNoCookie {
                return enhanceNoCookie
            }
            return nil
        case .qq:
            if let cookie = cookies[.qq], !cookie.isEmpty {
                return await resolveQQStream(songMid: track.sourceId, cookie: cookie, preferredQuality: preferredQuality)
            }
            return nil
        case .kugou:
            if let cookie = cookies[.kugou], !cookie.isEmpty {
                return await resolveKugouStream(hash: track.extraHash ?? track.sourceId, cookie: cookie, preferredQuality: preferredQuality, expectedDurationSec: track.durationSec)
            }
            return nil
        case .qishui:
            return await resolveQishuiStream(trackId: track.sourceId, cookie: cookies[.qishui], preferredQuality: preferredQuality, expectedDurationSec: track.durationSec)
        default:
            return nil
        }
    }


    func ensureNetEaseAnonCookie() async -> String? {
        if let hit = cachedNetEaseAnonCookie, Date().timeIntervalSince(hit.fetchedAt) < 12 * 3600 {
            return hit.cookie
        }
        let devId = Self.stableMusicDeviceId()
        let xorKey = Array("3go8&$8*3*3h0k(2)2".utf8)
        let devBytes = Array(devId.utf8)
        let xored = devBytes.enumerated().map { idx, b in b ^ xorKey[idx % xorKey.count] }
        let md5B64 = Data(Insecure.MD5.hash(data: Data(xored))).base64EncodedString()
        let encodedId = Data("\(devId) \(md5B64)".utf8).base64EncodedString()
        guard let res = await postNetEaseEAPI(apiPath: "/api/register/anonimous", payload: ["username": encodedId]),
              (res.json["code"] as? Int) == 200 else { return nil }
        var hdrs: [String: String] = [:]
        for (k, v) in res.http.allHeaderFields {
            if let ks = k as? String, let vs = v as? String { hdrs[ks] = vs }
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: hdrs, for: res.url)
        let merged = cookies.filter { !$0.value.isEmpty }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        guard !merged.isEmpty else { return nil }
        cachedNetEaseAnonCookie = (merged, Date())
        return merged
    }

    func fetchNetEaseEnhance(songId: String, level: String, encodeType: String, cookie: String?) async -> ResolvedAudio? {
        let extraCookie = (cookie?.isEmpty == false) ? cookie! : ""
        if let eapiRes = await postNetEaseEAPI(
            apiPath: "/api/song/enhance/player/url/v1",
            payload: ["ids": "[\(songId)]", "level": level, "encodeType": encodeType],
            extraCookie: extraCookie
        ),
           let arr = eapiRes.json["data"] as? [[String: Any]],
           let first = arr.first,
           let urlStr = first["url"] as? String, !urlStr.isEmpty,
           let audioURL = URL(string: Self.httpsURL(urlStr)) {
            let br = max(0, (first["br"] as? Int ?? 0) / 1000)
            let typeStr = (first["type"] as? String ?? "mp3").uppercased()
            let actualLevel = (first["level"] as? String ?? level).lowercased()
            let trialObj = first["freeTrialInfo"] as? [String: Any]
            let isTrial = trialObj != nil
            let trialSec: Int = {
                guard let t = trialObj else { return 30 }
                let s = (t["start"] as? Double) ?? Double(t["start"] as? Int ?? 0)
                let e = (t["end"] as? Double) ?? Double(t["end"] as? Int ?? 30)
                let diff = Int(round(e - s))
                return (5...90).contains(diff) ? diff : 30
            }()
            let brText = br > 0 ? "\(br)k" : "128k"
            let qLabel: String
            if isTrial {
                qLabel = "\(typeStr) \(brText) · \(trialSec)s试听"
            } else if actualLevel == "hires" || actualLevel == "jymaster" || br >= 1200 {
                qLabel = br > 0 ? "Hi-Res FLAC · \(br)k" : "Hi-Res 母带"
            } else if actualLevel == "lossless" || typeStr == "FLAC" || br >= 700 {
                qLabel = br > 0 ? "FLAC 无损 · \(br)k" : "FLAC 无损"
            } else if br >= 300 {
                qLabel = "\(typeStr) \(br)k"
            } else {
                qLabel = "\(typeStr) \(brText)"
            }
            return ResolvedAudio(
                url: audioURL,
                headers: [:],
                qualityLabel: qLabel,
                entitlement: isTrial ? .preview : .full,
                actualSource: .netease,
                isCached: false
            )
        }
        guard let url = URL(string: "https://music.163.com/api/song/enhance/player/url/v1?ids=%5B\(songId)%5D&level=\(level)&encodeType=\(encodeType)") else { return nil }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        if let cookie, !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let arr = root["data"] as? [[String: Any]],
              let first = arr.first,
              let urlStr = first["url"] as? String, !urlStr.isEmpty,
              let audioURL = URL(string: Self.httpsURL(urlStr)) else { return nil }
        let br = (first["br"] as? Int ?? 320_000) / 1000
        let typeStr = (first["type"] as? String ?? "mp3").uppercased()
        let isTrial = (first["freeTrialInfo"] is [String: Any])
        return ResolvedAudio(
            url: audioURL,
            headers: [:],
            qualityLabel: isTrial ? "30秒试听 · \(br)k" : (br >= 700 ? "FLAC 无损" : "\(typeStr) \(br)k"),
            entitlement: isTrial ? .preview : .full,
            actualSource: .netease,
            isCached: false
        )
    }

    func resolveRedirectLocation(for url: URL) async -> URL? {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let (_, resp) = try? await session.data(for: req, delegate: MusicNoRedirectDelegate()),
              let http = resp as? HTTPURLResponse else { return nil }
        if (300..<400).contains(http.statusCode),
           let loc = http.value(forHTTPHeaderField: "Location"),
           let target = URL(string: loc) {
            return target
        }
        return (200..<300).contains(http.statusCode) ? url : nil
    }


    // MARK: - Serverless Artist Detail & Album Detail

    func fetchArtistDetail(ref: MusicArtistRef) async -> MusicArtistDetail {
        var candidates: [String] = []
        if let pid = ref.pluginId, !pid.isEmpty { candidates.append(pid) }
        for rec in PluginStore.musicPlugins(capability: "artist") where !candidates.contains(rec.id) {
            candidates.append(rec.id)
        }
        for pid in candidates {
            if let d = await JSMusicProvider(pluginID: pid).artist(id: ref.artistId, name: ref.name) {
                return d
            }
        }
        let hits = await search(query: ref.name, enabledSources: [.plugin], nasConfigs: [])
        return MusicArtistDetail(
            id: ref.id,
            name: ref.name,
            source: ref.source,
            coverURL: ref.coverURL ?? hits.first?.coverURL ?? "",
            bio: "",
            hotSongs: hits,
            albums: []
        )
    }

    func fetchNetEaseArtistTop(artistId: String) async -> ((name: String, coverURL: String, bio: String), [MusicTrack]) {
        guard let url = URL(string: "https://music.163.com/api/v1/artist/\(artistId)") else { return (("", "", ""), []) }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (("", "", ""), []) }
        let artist = root["artist"] as? [String: Any]
        let name = artist?["name"] as? String ?? ""
        let pic = Self.httpsURL(artist?["picUrl"] as? String ?? artist?["img1v1Url"] as? String ?? "")
        let bio = (artist?["briefDesc"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSongs = root["hotSongs"] as? [[String: Any]] ?? []
        let tracks: [MusicTrack] = rawSongs.prefix(30).compactMap { t in
            guard let tid = t["id"] else { return nil }
            let sid = String(describing: tid)
            let title = (t["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let arList = t["ar"] as? [[String: Any]] ?? []
            let artists = arList.compactMap { $0["name"] as? String }.joined(separator: " / ")
            let arId = arList.first?["id"].map { String(describing: $0) } ?? artistId
            let al = t["al"] as? [String: Any]
            let album = al?["name"] as? String ?? ""
            let alId = al?["id"].map { String(describing: $0) }
            let cover = Self.httpsURL(al?["picUrl"] as? String ?? pic)
            let dt = (t["dt"] as? Double ?? Double(t["dt"] as? Int ?? 210_000)) / 1000.0
            let fee = t["fee"] as? Int ?? 0
            return MusicTrack(
                id: "netease:\(sid)",
                source: .netease,
                sourceId: sid,
                title: title,
                artist: artists.isEmpty ? name : artists,
                album: album,
                coverURL: cover,
                durationSec: max(30, dt),
                qualityLabel: (fee == 1 || fee == 4) ? "320k / 自动换源" : "HQ 320k",
                entitlement: (fee == 1 || fee == 4) ? .preview : .full,
                streamURL: nil,
                streamHeaders: nil,
                pluginId: nil,
                extraHash: nil,
                artistId: arId,
                albumId: alId
            )
        }
        return ((name, pic, bio), tracks)
    }

    func fetchNetEaseArtistAlbums(artistId: String, artistName: String) async -> [MusicAlbumSummary] {
        guard let url = URL(string: "https://music.163.com/api/artist/albums/\(artistId)?limit=18") else { return [] }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let hotAlbums = root["hotAlbums"] as? [[String: Any]] else { return [] }
        let df = DateFormatter()
        df.dateFormat = "yyyy"
        return hotAlbums.compactMap { al in
            guard let idVal = al["id"] else { return nil }
            let id = String(describing: idVal)
            let name = al["name"] as? String ?? ""
            guard !name.isEmpty else { return nil }
            let pic = Self.httpsURL(al["picUrl"] as? String ?? "")
            let size = al["size"] as? Int ?? 0
            let pubMs = al["publishTime"] as? Double ?? Double(al["publishTime"] as? Int64 ?? 0)
            let year = pubMs > 0 ? df.string(from: Date(timeIntervalSince1970: pubMs / 1000.0)) : nil
            return MusicAlbumSummary(id: id, name: name, artist: artistName, artistId: artistId, source: .netease, coverURL: pic, yearText: year, trackCount: size)
        }
    }

    func fetchAlbumDetail(ref: MusicAlbumRef) async -> MusicAlbumDetail {
        var candidates: [String] = []
        if let pid = ref.pluginId, !pid.isEmpty { candidates.append(pid) }
        for rec in PluginStore.musicPlugins(capability: "album") where !candidates.contains(rec.id) {
            candidates.append(rec.id)
        }
        for pid in candidates {
            if let d = await JSMusicProvider(pluginID: pid).album(id: ref.albumId, name: ref.name, artist: ref.artist) {
                return d
            }
        }
        let fallbackTracks = await search(query: "\(ref.name) \(ref.artist)", enabledSources: [.plugin], nasConfigs: [])
        return MusicAlbumDetail(
            id: ref.id,
            name: ref.name,
            artist: ref.artist,
            artistId: ref.artistId,
            source: ref.source,
            coverURL: ref.coverURL ?? fallbackTracks.first?.coverURL ?? "",
            releaseDate: nil,
            company: nil,
            description: "",
            tracks: fallbackTracks
        )
    }

    // MARK: - Synced Lyrics (Installed Music Plugin -> LX JS -> LRCLIB -> Cross-Plugin Match)

    func fetchLyrics(for track: MusicTrack, lrclibEnabled: Bool) async -> [MusicLyricLine] {
        // 1) Track's own music plugin (idj1 or MusicFree)
        if let pid = track.pluginId, !pid.isEmpty {
            if pid.hasPrefix("mf:"), let mf = MusicFreePluginStore.pluginSync(forPluginID: pid) {
                let own = await MusicFreeRuntime.resolveLyrics(cfg: mf, track: track)
                if !own.isEmpty { return own }
            } else {
                let own = await JSMusicProvider(pluginID: pid).lyrics(for: track)
                if !own.isEmpty { return own }
            }
        }

        // 1.5) Dedicated MusicFree lyric plugins (e.g. 歌词千寻 / 歌词网)
        for mf in MusicFreePluginStore.enabledPluginsSync(capability: "lyric") where mf.pluginID != track.pluginId {
            if mf.supports("search") {
                let hits = await MusicFreeRuntime.search(cfg: mf, query: "\(track.title) \(track.primaryArtistName)", page: 1, limit: 5)
                if let match = Self.bestMatch(in: hits, target: track) {
                    let res = await MusicFreeRuntime.resolveLyrics(cfg: mf, track: match)
                    if !res.isEmpty { return res }
                }
            } else {
                let res = await MusicFreeRuntime.resolveLyrics(cfg: mf, track: track)
                if !res.isEmpty { return res }
            }
        }

        // 2) Enabled LX Music custom JS sources (when script declares `lyric` action)
        let lxSources = await MainActor.run { LXMusicSourceStore.shared.enabledSources }
        if !lxSources.isEmpty {
            let lxLyrics = await LXMusicRuntime.resolveLyrics(for: track, sources: lxSources)
            if !lxLyrics.isEmpty { return lxLyrics }
        }

        // 3) Public zero-auth LRCLIB (open-source community lyrics database, user-toggleable)
        if lrclibEnabled {
            let primaryArtist = track.artist.components(separatedBy: "/").first?.trimmingCharacters(in: .whitespaces) ?? track.artist
            var comps = URLComponents(string: "https://lrclib.net/api/get")
            comps?.queryItems = [
                URLQueryItem(name: "track_name", value: track.title),
                URLQueryItem(name: "artist_name", value: primaryArtist)
            ]
            if let url = comps?.url {
                var req = URLRequest(url: url)
                req.setValue("iDuanJu/1.6 (https://github.com/my-name-is-alan/iDuanJu)", forHTTPHeaderField: "User-Agent")
                if let (data, resp) = try? await session.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    if let synced = root["syncedLyrics"] as? String, !synced.isEmpty {
                        let parsed = MusicLyricsParser.parse(lrc: synced)
                        if !parsed.isEmpty { return parsed }
                    }
                    if let plain = root["plainLyrics"] as? String, !plain.isEmpty {
                        let lines = plain.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        let step = max(2.5, track.durationSec / Double(max(lines.count, 1)))
                        return lines.enumerated().map { i, txt in MusicLyricLine(id: i, timeSec: Double(i) * step, text: txt) }
                    }
                }
            }
        }

        // 4) Cross-plugin lyrics fallback (covers NAS tracks using any installed music plugin)
        for rec in PluginStore.musicPlugins(capability: "lyrics") where rec.id != track.pluginId {
            let prov = JSMusicProvider(pluginID: rec.id)
            let hits = await prov.search("\(track.title) \(track.primaryArtistName)", limit: 5)
            if let match = Self.bestMatch(in: hits, target: track) {
                let res = await prov.lyrics(for: match)
                if !res.isEmpty { return res }
            }
        }
        return []
    }

    func fetchNetEaseLyrics(songId: String) async -> [MusicLyricLine] {
        guard !songId.isEmpty,
              let url = URL(string: "https://music.163.com/api/song/lyric?id=\(Self.urlValueEnc(songId))&lv=1&tv=1&rv=1") else { return [] }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let lrc = (root["lrc"] as? [String: Any])?["lyric"] as? String ?? ""
        let trans = (root["tlyric"] as? [String: Any])?["lyric"] as? String
        let roma = (root["romalrc"] as? [String: Any])?["lyric"] as? String
        return MusicLyricsParser.parse(lrc: lrc, translation: trans, romaji: roma)
    }

    func fetchQQLyrics(songMid: String) async -> [MusicLyricLine] {
        let mid = songMid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mid.isEmpty,
              let url = URL(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=\(Self.urlValueEnc(mid))&nobase64=1&format=json&g_tk=5381") else { return [] }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let rawLrc = root["lyric"] as? String ?? ""
        guard !rawLrc.isEmpty else { return [] }
        let rawTrans = root["trans"] as? String
        return MusicLyricsParser.parse(lrc: rawLrc, translation: rawTrans)
    }

    func fetchKugouLyrics(hash: String, title: String, artist: String, durationSec: Double) async -> [MusicLyricLine] {
        let cleanHash = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        let durMs = max(1000, Int(durationSec * 1000))
        let kw = Self.urlValueEnc("\(artist)-\(title)")
        let searchStr = !cleanHash.isEmpty
            ? "https://lyrics.kugou.com/search?ver=1&man=yes&client=pc&hash=\(Self.urlValueEnc(cleanHash))&duration=\(durMs)&keyword=\(kw)"
            : "https://lyrics.kugou.com/search?ver=1&man=yes&client=pc&duration=\(durMs)&keyword=\(kw)"
        guard let searchURL = URL(string: searchStr) else { return [] }
        var sReq = URLRequest(url: searchURL)
        sReq.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let (sData, sResp) = try? await session.data(for: sReq),
              (sResp as? HTTPURLResponse)?.statusCode == 200,
              let sRoot = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any],
              let cands = sRoot["candidates"] as? [[String: Any]],
              let first = cands.first,
              let cid = first["id"].map({ String(describing: $0) }),
              let key = first["accesskey"] as? String,
              !cid.isEmpty, !key.isEmpty,
              let dlURL = URL(string: "https://lyrics.kugou.com/download?ver=1&client=pc&id=\(Self.urlValueEnc(cid))&accesskey=\(Self.urlValueEnc(key))&fmt=lrc&charset=utf8") else { return [] }
        var dReq = URLRequest(url: dlURL)
        dReq.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let (dData, dResp) = try? await session.data(for: dReq),
              (dResp as? HTTPURLResponse)?.statusCode == 200,
              let dRoot = (try? JSONSerialization.jsonObject(with: dData)) as? [String: Any],
              let b64 = dRoot["content"] as? String,
              let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
              let lrcStr = String(data: decoded, encoding: .utf8), !lrcStr.isEmpty else { return [] }
        return MusicLyricsParser.parse(lrc: lrcStr)
    }

}
