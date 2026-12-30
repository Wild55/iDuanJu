import Foundation
import Network
import Combine
import AVFoundation
import UIKit

/// DLNA casting (user 2026-12-24): SSDP discovery + AVTransport SOAP.
/// Own device list (no system volume slider); stream URL is the LAN
/// proxy address so the TV can reach the phone.
@MainActor
final class DLNACaster: ObservableObject {
    struct Device: Identifiable, Equatable {
        let id: String
        let name: String
        let controlURL: URL
        var renderingURL: URL?
        var renderingVersion: Int = 1
        var avVersion: Int = 1
    }
    @Published var devices: [Device] = []
    var diagLines: [String] = []
    func diag(_ s: String) { diagLines.append(s); if diagLines.count > 60 { diagLines.removeFirst(diagLines.count - 60) }; UIPasteboard.general.string = diagLines.joined(separator: "\n") }
    @Published var searching = false
    @Published var casting: Device?
    @Published var isPaused = false
    @Published var volume: Int?
    /// 1.0.91: bumped when the TV itself stopped; the player page
    /// observes it to resume locally at the cast position.
    @Published var tvStopCount = 0
    private var keepAlive: AVAudioPlayer?
    func startKeepAlive() {
        // Silent loop so iOS doesn't suspend us while casting (TV pulls via phone proxy).
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if keepAlive == nil {
            let sr = 8000.0; let frames = Int(sr)
            var data = Data()
            func le32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
            func le16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
            data.append("RIFF".data(using: .ascii)!); le32(UInt32(36 + frames * 2)); data.append("WAVEfmt ".data(using: .ascii)!)
            le32(16); le16(1); le16(1); le32(UInt32(sr)); le32(UInt32(sr) * 2); le16(2); le16(16)
            data.append("data".data(using: .ascii)!); le32(UInt32(frames * 2)); data.append(Data(count: frames * 2))
            keepAlive = try? AVAudioPlayer(data: data); keepAlive?.numberOfLoops = -1; keepAlive?.volume = 0
        }
        keepAlive?.play()
    }
    func stopKeepAlive() { keepAlive?.stop() }
    private var seen = Set<String>()
    private var basePosition: Double = 0
    private var castOffset: Double = 0
    private var lastURL: URL?
    private var lastTitle = ""
    private var lastSubtitle: URL?
    private var startedAt: Date?
    // 1.0.90 position model: local clock is the only driver;
    // RelTime only calibrates (see refreshPosition).
    private var seekEpoch = 0
    private var lastSeekAt = Date.distantPast
    private var lastRelSec: Double?
    private var sameRelCount = 0
    private var relTimeUnreliable = false
    private var epochFloor: Double = 0
    // 1.0.91: state分档 / 起播对表. pausedStateCount debounces a
    // remote pause (3 polls); stoppedStateCount debounces a TV-side
    // stop before ending the session; remotePaused marks a pause we
    // synced from the TV so a remote resume can sync back (an
    // app-initiated pause must not auto-resume on a stale PLAYING).
    private var pausedStateCount = 0
    private var stoppedStateCount = 0
    private var remotePaused = false
    private var castInFlight = false
    private var startAlignPending = false
    private var alignPrevRel: Double?
    private var lastLoggedState: String?
    // 1.0.93 slew display: position advances at dispRate (1.0-1.25
    // chasing, <1 waiting when ahead), never jumps, never goes back
    // except an explicit seek/cast reset.
    private var dispPos: Double = 0
    private var dispAt = Date()
    private var dispRate: Double = 1
    private var slopeGoodCount = 0
    private var lastRelSample: (rel: Double, at: Date)?
    var position: Double {
        if isPaused || startedAt == nil { return max(dispPos, epochFloor) }
        let p = dispPos + Date().timeIntervalSince(dispAt) * dispRate
        return max(p, epochFloor)
    }
    private func resetDisplay(to p: Double, rate: Double = 1) {
        dispPos = p; dispAt = Date(); dispRate = rate
    }
    private func commitDisplay() { dispPos = position; dispAt = Date() }

    func search(keepExisting: Bool = false) {
        if !keepExisting { devices = []; seen = [] }
        searching = true
        // 1.0.74: NWConnection to the SSDP multicast group found
        // nothing on device (multicast needs a special entitlement;
        // unicast replies also don't match a multicast-bound
        // connection). Use a plain UDP socket: send M-SEARCH to the
        // multicast group AND the subnet broadcast, receive the
        // unicast replies on the same socket. Several ST values —
        // some TVs only answer MediaRenderer / ssdp:all.
        // Incremental (1.0.77): show each device as soon as it answers.
        Task.detached(priority: .userInitiated) { [weak self] in
            _ = Self.discoverLocations { loc in
                Task { @MainActor in
                    guard let self, !self.seen.contains(loc) else { return }
                    self.seen.insert(loc); self.diag("ssdp \(loc)")
                    if let url = URL(string: loc) { await self.loadDevice(url) }
                }
            }
            await MainActor.run { self?.searching = false }
        }
    }

    nonisolated private static func discoverLocations(onLocation: @escaping @Sendable (String) -> Void = { _ in }) -> [String] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return [] }
        var tv = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var targets = ["239.255.255.250", "255.255.255.255"]
        if let bcast = subnetBroadcast() { targets.append(bcast) }
        // 1.0.83: unicast M-SEARCH to every subnet host — multicast
        // needs an entitlement this build lacks, some TVs only answer
        // unicast (极光快投 evidence 2026-12-27).
        targets += subnetHosts()
        let sts = ["urn:schemas-upnp-org:service:AVTransport:1",
                   "urn:schemas-upnp-org:service:AVTransport:2",
                   "urn:schemas-upnp-org:device:MediaRenderer:1",
                   "urn:schemas-upnp-org:device:MediaRenderer:2",
                   "urn:schemas-upnp-org:service:RenderingControl:1",
                   "urn:schemas-upnp-org:device:MediaRenderer:3",
                   "upnp:rootdevice",
                   "ssdp:all"]
        var found: [String] = []
        var foundSet = Set<String>()
        let deadline = Date().addingTimeInterval(12)
        var round = 0
        while Date() < deadline {
            if round < 5 {
                for st in sts {
                    let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\n\r\n"
                    for target in targets {
                        var dst = sockaddr_in()
                        dst.sin_family = sa_family_t(AF_INET)
                        dst.sin_port = in_port_t(1900).bigEndian
                        dst.sin_addr.s_addr = inet_addr(target)
                        _ = msg.withCString { cstr in
                            withUnsafePointer(to: &dst) {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    sendto(fd, cstr, strlen(cstr), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                                }
                            }
                        }
                    }
                }
                round += 1
            }
            var buf = [UInt8](repeating: 0, count: 8192)
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0 else { continue }
            let text = String(decoding: buf[..<n], as: UTF8.self)
            for line in text.split(separator: "\r\n") where line.lowercased().hasPrefix("location:") {
                let loc = line.dropFirst("location:".count).trimmingCharacters(in: .whitespaces)
                if !loc.isEmpty, !foundSet.contains(loc) {
                    foundSet.insert(loc); found.append(loc); onLocation(loc)
                }
            }
        }
        return found
    }

    nonisolated private static func subnetBroadcast() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let c = cur {
            defer { cur = c.pointee.ifa_next }
            guard let name = c.pointee.ifa_name, String(cString: name) == "en0",
                  let sa = c.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  let mask = c.pointee.ifa_netmask else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let bcast = ip | ~m
            var out = in_addr(s_addr: bcast)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &out, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buf)
        }
        return nil
    }

    nonisolated private static func subnetHosts() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let c = cur {
            defer { cur = c.pointee.ifa_next }
            guard let name = c.pointee.ifa_name, String(cString: name) == "en0",
                  let sa = c.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  let mask = c.pointee.ifa_netmask else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let base = ip & m; let count = ~m
            guard count > 0, count <= 1024 else { return [] }
            return (1..<count).map { h in
                let v = base | h
                return "\((v >> 24) & 255).\((v >> 16) & 255).\((v >> 8) & 255).\(v & 255)"
            }
        }
        return []
    }

    private func loadDevice(_ url: URL) async {
        var descReq = URLRequest(url: url); descReq.timeoutInterval = 5
        guard let (data, _) = try? await URLSession.shared.data(for: descReq) else { diag("desc fail \(url.absoluteString)"); return }
        // 1.0.83: some domestic TVs serve GBK descriptions.
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        guard let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: gb) ?? String(data: data, encoding: .isoLatin1) else { diag("desc decode fail \(url.absoluteString)"); return }
        let name = Self.tag(xml, "friendlyName") ?? url.host ?? "电视"
        // find AVTransport service block
        guard let svcRange = xml.range(of: "AVTransport") else { diag("no AVTransport \(name)"); return }
        let tail = String(xml[svcRange.lowerBound...])
        guard let ctrl = Self.tag(tail, "controlURL") else { diag("no controlURL \(name)"); return }
        let base = Self.tag(xml, "URLBase").flatMap { URL(string: $0) } ?? url
        guard let control = Self.joinURL(base: base, path: ctrl) else { diag("bad controlURL \(name) \(ctrl)"); return }
        var rendering: URL?
        var renderingVersion = 1
        if let rRange = xml.range(of: "RenderingControl") {
            let rTail = String(xml[rRange.lowerBound...])
            if let rCtrl = Self.tag(rTail, "controlURL") {
                rendering = Self.joinURL(base: base, path: rCtrl)
            }
            // serviceType is urn:...:RenderingControl:N — some TVs reject
            // the :1 namespace when they advertise :2.
            if let m = xml.range(of: #"urn:schemas-upnp-org:service:RenderingControl:(\d)"#, options: .regularExpression) {
                renderingVersion = Int(xml[m].suffix(1)) ?? 1
            }
        }
        var avVersion = 1
        if let m = xml.range(of: #"urn:schemas-upnp-org:service:AVTransport:(\d)"#, options: .regularExpression) {
            avVersion = Int(xml[m].suffix(1)) ?? 1
        }
        let dev = Device(id: url.absoluteString, name: name, controlURL: control, renderingURL: rendering, renderingVersion: renderingVersion, avVersion: avVersion)
        diag("device \(name) ctrl=\(control.absoluteString) rend=\(rendering?.absoluteString ?? "nil") rv=\(renderingVersion) av=\(avVersion)")
        if !devices.contains(dev) { devices.append(dev) }
    }

    static func tag(_ xml: String, _ name: String) -> String? {
        // Tolerant: some devices use attributes or namespace prefixes.
        let pattern = "<(?:[A-Za-z0-9_-]+:)?\(name)(?:\\s[^>]*)?>(.*?)</(?:[A-Za-z0-9_-]+:)?\(name)>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let m = re.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let r = Range(m.range(at: 1), in: xml) else { return nil }
        return String(xml[r]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func joinURL(base: URL, path: String) -> URL? {
        if let u = URL(string: path), u.scheme != nil, u.host != nil { return u }
        // 1.0.84: 极光快投 controlURL is a colon-bearing relative path
        // (_urn:schemas-upnp-org:service:AVTransport_control) that
        // URL(string:relativeTo:) rejects; join manually.
        guard let scheme = base.scheme, let host = base.host else { return nil }
        let port = base.port.map { ":\($0)" } ?? ""
        let p = path.hasPrefix("/") ? path : "/" + path
        return URL(string: "\(scheme)://\(host)\(port)\(p)")
    }

    func cast(to dev: Device, url: URL, title: String, startAt: Double = 0, subtitleURL: URL? = nil, duration: Double = 0) async {
        castInFlight = true
        pausedStateCount = 0; stoppedStateCount = 0; remotePaused = false
        startAlignPending = true; alignPrevRel = nil; lastLoggedState = nil
        casting = dev
        Prefetcher.castingMode = true; startKeepAlive()
        isPaused = false
        castOffset = startAt
        basePosition = startAt
        resetDisplay(to: startAt); slopeGoodCount = 0; lastRelSample = nil
        startedAt = nil
        seekEpoch += 1; epochFloor = startAt
        relTimeUnreliable = false; sameRelCount = 0; lastRelSec = nil
        lastSeekAt = Date()
        lastURL = url; lastTitle = title; lastSubtitle = subtitleURL
        // 1.0.83: full playlist (no trim — trimmed timeline made TV
        // progress sit at 0); position via Seek after Play. Escape
        // & in URLs/title: raw & made strict TVs (小柚) reply 500.
        let dur = duration > 0 ? " duration=\"\(Self.hms(duration))\"" : ""
        var castURL = url
        if startAt > 1, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.queryItems = (comps.queryItems ?? []) + [URLQueryItem(name: "xstart", value: String(Int(startAt)))]
            castURL = comps.url ?? url
        }
        let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>\(Self.esc(title))</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo=\"http-get:*:*:*\"\(dur)>\(Self.esc(castURL.absoluteString))</res></item></DIDL-Lite>"
        diag("cast \(dev.name) start=\(Int(startAt)) url=\(castURL.absoluteString)")
        // 1.0.84: DIDL escaped as a whole (double layer) — single-layer
        // left raw & in res after envelope parsing, strict TVs 500.
        let setOK = await soap(dev, action: "SetAVTransportURI", body: "<InstanceID>0</InstanceID><CurrentURI>\(Self.esc(castURL.absoluteString))</CurrentURI><CurrentURIMetaData>\(Self.esc(didl))</CurrentURIMetaData>")
        guard setOK else { diag("cast rejected by \(dev.name)"); casting = nil; castInFlight = false; startAlignPending = false; return }
        // 1.0.85: Seek immediately (queueable TVs land on target without
        // playing the beginning), again after PLAYING, then Pause-Seek-Play.
        if startAt > 1 { _ = await soapOK(dev, action: "Seek", body: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(Self.hms(startAt))</Target>") }
        await soap(dev, action: "Play", body: "<InstanceID>0</InstanceID><Speed>1</Speed>")
        // 1.0.84: Seek during TRANSITIONING is rejected (701) — first
        // cast started from 0, second worked. Wait for PLAYING first.
        _ = await waitTransport(dev, "PLAYING", timeout: 4)
        startedAt = Date()
        if startAt > 1 {
            var ok = await soapOK(dev, action: "Seek", body: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(Self.hms(startAt))</Target>")
            if !ok {
                try? await Task.sleep(nanoseconds: 500_000_000)
                ok = await soapOK(dev, action: "Seek", body: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(Self.hms(startAt))</Target>")
            }
            if !ok {
                _ = await soap(dev, action: "Pause", body: "<InstanceID>0</InstanceID>")
                ok = await soapOK(dev, action: "Seek", body: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(Self.hms(startAt))</Target>")
                _ = await soap(dev, action: "Play", body: "<InstanceID>0</InstanceID><Speed>1</Speed>")
            }
            if ok { castOffset = 0; basePosition = startAt; startedAt = Date() }
            else { diag("seek unsupported at cast, keep startAt"); basePosition = startAt; startedAt = Date() }
        }
        castInFlight = false
    }
    private func waitTransport(_ dev: Device, _ want: String, timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let st = await soapValue(dev.controlURL, service: "AVTransport:\(dev.avVersion)",
                                        action: "GetTransportInfo",
                                        body: "<InstanceID>0</InstanceID>", tag: "CurrentTransportState"),
               st == want { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }
    func pause() async {
        commitDisplay(); basePosition = dispPos; epochFloor = basePosition; startedAt = nil; isPaused = true; remotePaused = false
        if let d = casting { await soap(d, action: "Pause", body: "<InstanceID>0</InstanceID>") }
    }
    func play() async {
        commitDisplay(); basePosition = dispPos; epochFloor = basePosition; dispRate = 1; dispAt = Date()
        startedAt = Date(); isPaused = false; remotePaused = false; pausedStateCount = 0
        if let d = casting { await soap(d, action: "Play", body: "<InstanceID>0</InstanceID><Speed>1</Speed>") }
    }
    func togglePause() async { if isPaused { await play() } else { await pause() } }
    func stop() async {
        // Optimistic (1.0.76): clear casting first so the control page
        // exits immediately; a slow TV must not hold the UI hostage.
        let d = casting; casting = nil; Prefetcher.castingMode = false; stopKeepAlive(); isPaused = false; startedAt = nil
        castInFlight = false; startAlignPending = false; remotePaused = false; pausedStateCount = 0; stoppedStateCount = 0
        if let d { await soap(d, action: "Stop", body: "<InstanceID>0</InstanceID>") }
    }
    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    static func hms(_ sec: Double) -> String {
        let t = Int(sec); return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
    }
    func seek(seconds: Double) async {
        guard let d = casting else { return }
        let target = max(0, seconds)
        // 1.0.83: real DLNA Seek; recasting reset TV timeline to 0.
        var ok = await soapOK(d, action: "Seek", body: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(Self.hms(target))</Target>")
        if !ok {
            try? await Task.sleep(nanoseconds: 500_000_000)
            ok = await soapOK(d, action: "Seek", body: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(Self.hms(target))</Target>")
        }
        diag("castSeek target=\(Int(target)) ok=\(ok) dev=\(d.name)")
        if ok {
            seekEpoch += 1; epochFloor = target
            relTimeUnreliable = false; sameRelCount = 0; lastRelSec = nil
            pausedStateCount = 0; stoppedStateCount = 0
            startAlignPending = false; alignPrevRel = nil
            lastSeekAt = Date()
            basePosition = target; castOffset = 0; startedAt = isPaused ? nil : Date(); resetDisplay(to: target); slopeGoodCount = 0; lastRelSample = nil
        }
        else if let url = lastURL {
            await cast(to: d, url: url, title: lastTitle, startAt: target, subtitleURL: lastSubtitle)
        }
    }
    func seekBy(_ delta: Double) async { await seek(seconds: position + delta) }

    /// Sync the progress bar with what the TV is actually playing
    /// (user 2026-12-25: 播到哪显示到哪) instead of trusting local elapsed.
    func refreshPosition() async {
        guard let d = casting else { return }
        let tReq = Date()
        guard let rel = await soapValue(d.controlURL, service: "AVTransport:\(d.avVersion)",
                                        action: "GetPositionInfo",
                                        body: "<InstanceID>0</InstanceID>", tag: "RelTime")
        else { return }
        let parts = rel.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return }
        // Extrapolate SOAP latency (100-300 ms) off the sample.
        let relSec = parts[0] * 3600 + parts[1] * 60 + parts[2] + Date().timeIntervalSince(tReq)
        let state = await soapValue(d.controlURL, service: "AVTransport:\(d.avVersion)",
                                    action: "GetTransportInfo",
                                    body: "<InstanceID>0</InstanceID>", tag: "CurrentTransportState")
        // 1.0.90: local clock drives position; startedAt is set only
        // at cast start / play() resume / seek landing. RelTime only
        // calibrates. 1.0.91: judge relTimeUnreliable BEFORE the state
        // branch (the old non-PLAYING freeze returned first, so a TV
        // that never reports PLAYING — 小柚 — froze every poll and the
        // unreliable check was unreachable), then分档 the state:
        // only an explicit PAUSED_PLAYBACK (3 polls) freezes, only
        // STOPPED/NO_MEDIA_PRESENT (3 polls, session established)
        // ends the session; TRANSITIONING/empty/unknown never freeze.
        if state != lastLoggedState {
            lastLoggedState = state
            diag("pos state=\(state ?? "nil") rel=\(Int(relSec)) paused=\(isPaused) unrel=\(relTimeUnreliable)")
        }
        // 1.0.93 slope判据: bursty RelTime （小柚停几秒跳一截） has
        // slope 0,0,4 — never 3 consecutive slopes in [0.5,1.5].
        var slope = -1.0
        if !isPaused, relSec > 0, state != "PAUSED_PLAYBACK",
           state != "STOPPED", state != "NO_MEDIA_PRESENT" {
            if let prev = lastRelSample {
                let dt = Date().timeIntervalSince(prev.at)
                if dt > 0.3 {
                    slope = (relSec - prev.rel) / dt
                    if slope >= 0.5, slope <= 1.5 { slopeGoodCount += 1 } else { slopeGoodCount = 0 }
                    relTimeUnreliable = slopeGoodCount < 3
                }
            }
            lastRelSample = (relSec, Date())
        }
        lastRelSec = relSec
        guard !castInFlight else { return }
        switch state {
        case "PAUSED_PLAYBACK":
            stoppedStateCount = 0
            guard !isPaused else { return }
            pausedStateCount += 1
            if pausedStateCount >= 3 {
                commitDisplay(); basePosition = dispPos; epochFloor = basePosition; startedAt = nil
                isPaused = true; remotePaused = true
                diag("pos remotePause rel=\(Int(relSec))")
            }
            return
        case "STOPPED", "NO_MEDIA_PRESENT":
            pausedStateCount = 0
            stoppedStateCount += 1
            if stoppedStateCount >= 3 {
                diag("pos tvStopped state=\(state ?? "") rel=\(Int(relSec))")
                basePosition = position; epochFloor = basePosition
                tvStopCount += 1
                await stop()
            }
            return
        case "PLAYING":
            pausedStateCount = 0; stoppedStateCount = 0
            if isPaused, remotePaused {
                // TV resumed from its own remote: sync back.
                commitDisplay(); basePosition = dispPos; epochFloor = basePosition; dispRate = 1; dispAt = Date()
                startedAt = Date(); isPaused = false; remotePaused = false
                diag("pos remoteResume rel=\(Int(relSec))")
            }
        default:
            // TRANSITIONING / empty / unknown / nil: transient, keep
            // the local clock running (1.0.91 小柚 freeze fix).
            pausedStateCount = 0; stoppedStateCount = 0
        }
        guard !isPaused else { return }
        if startedAt == nil { startedAt = Date() } // resume detected
        // 1.0.91 起播对表: local clock starts when the TV first
        // reports PLAYING, seconds before picture/progress actually
        // moves, so the bar ran a few seconds fast （当贝/极光）.
        // First trustworthy RelTime (>0 and increasing across two
        // polls — never align on a loading 0) hard-aligns once,
        // atomically with epochFloor so the floor cannot veto the
        // pull-back. Absorption ratio unchanged (no 1.0.89 jumps).
        if startAlignPending {
            if relTimeUnreliable { startAlignPending = false; alignPrevRel = nil }
            else if relSec > 0 {
                if let prev = alignPrevRel, relSec > prev {
                    basePosition = relSec; startedAt = Date(); epochFloor = relSec; resetDisplay(to: relSec)
                    startAlignPending = false; alignPrevRel = nil
                    diag("pos startAlign rel=\(Int(relSec)) epoch=\(seekEpoch)")
                    return
                }
                alignPrevRel = relSec
            }
            return
        }
        guard relSec > 0, Date().timeIntervalSince(lastSeekAt) >= 1.5 else { return }
        commitDisplay()
        let drift = relSec - dispPos
        diag("align rel=\(String(format: "%.1f", relSec)) disp=\(String(format: "%.1f", dispPos)) drift=\(String(format: "%.1f", drift)) slope=\(String(format: "%.2f", slope)) bursty=\(relTimeUnreliable)")
        if relTimeUnreliable {
            dispRate = 1 // pure local clock, no calibration
            return
        }
        if drift > 5 {
            // Controlled step: at most +2 s per poll, never instant.
            dispPos += 2; dispAt = Date(); dispRate = 1.25
            epochFloor = min(epochFloor, dispPos)
        } else if drift > 0.3 {
            dispRate = drift > 3 ? 1.25 : 1.1
        } else if drift < -0.3 {
            dispRate = 0.5 // ahead: wait, never go back
        } else {
            dispRate = 1
        }
        basePosition = dispPos; startedAt = Date()
    }
    func volume(by delta: Int) async {
        guard let d = casting else { return }
        // Some renderers expose RenderingControl on the AVTransport
        // control URL or omit it from the description; fall back to it.
        let rURL = d.renderingURL ?? d.controlURL
        let svc = "RenderingControl:\(d.renderingVersion)"
        let cur = await soapValue(rURL, service: svc, action: "GetVolume",
                                  body: "<InstanceID>0</InstanceID><Channel>Master</Channel>", tag: "CurrentVolume")
        let now = Int(cur ?? "") ?? volume ?? 20
        let step = delta > 0 ? max(delta, 5) : min(delta, -5)
        let next = min(100, max(0, now + step))
        volume = next
        diag("volume \(now)->\(next) url=\(rURL.absoluteString) svc=\(svc) cur=\(cur ?? "nil")")
        // Single jump (user 2026-12-25: 不要一格一格加).
        _ = await soapValue(rURL, service: svc, action: "SetVolume",
                            body: "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>\(next)</DesiredVolume>", tag: "DesiredVolume")
    }

    private func soapValue(_ url: URL, service: String, action: String, body: String, tag: String) async -> String? {
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"urn:schemas-upnp-org:service:\(service.contains(":") ? service : service + ":1")\">\(body)</u:\(action)></s:Body></s:Envelope>"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:\(service.contains(":") ? service : service + ":1")#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(xml.utf8)
        req.timeoutInterval = 4
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { diag("soapV \(action) fail"); return nil }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(data: data, encoding: .utf8) ?? ""
        if code != 200 { diag("soapV \(action) http=\(code)") }
        return Self.tag(text, tag)
    }

    @discardableResult
    private func soapOK(_ dev: Device, action: String, body: String) async -> Bool {
        await soap(dev, action: action, body: body)
    }
    @discardableResult
    private func soap(_ dev: Device, action: String, body: String) async -> Bool {
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"urn:schemas-upnp-org:service:AVTransport:\(dev.avVersion)\">\(body)</u:\(action)></s:Body></s:Envelope>"
        var req = URLRequest(url: dev.controlURL)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:AVTransport:\(dev.avVersion)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(xml.utf8)
        req.timeoutInterval = 4
        if let (data, resp) = try? await URLSession.shared.data(for: req) {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            diag("soap \(action) http=\(code) \(String(data: data, encoding: .utf8)?.prefix(120) ?? "")")
            return code == 200
        } else { diag("soap \(action) fail"); return false }
    }
}
