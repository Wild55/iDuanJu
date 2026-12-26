import Foundation
import Network
import Combine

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
    }
    @Published var devices: [Device] = []
    @Published var diagLog: [String] = []
    func diag(_ s: String) { diagLog.append(s); if diagLog.count > 40 { diagLog.removeFirst(diagLog.count - 40) } }
    @Published var searching = false
    @Published var casting: Device?
    @Published var isPaused = false
    @Published var volume: Int?
    private var seen = Set<String>()
    private var basePosition: Double = 0
    private var castOffset: Double = 0
    private var lastURL: URL?
    private var lastTitle = ""
    private var lastSubtitle: URL?
    private var startedAt: Date?
    var position: Double {
        guard let startedAt, !isPaused else { return basePosition }
        return basePosition + Date().timeIntervalSince(startedAt)
    }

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

    private func loadDevice(_ url: URL) async {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let xml = String(data: data, encoding: .utf8) else { diag("desc fail \(url.absoluteString)"); return }
        let name = Self.tag(xml, "friendlyName") ?? url.host ?? "电视"
        // find AVTransport service block
        guard let svcRange = xml.range(of: "AVTransport") else { diag("no AVTransport \(name)"); return }
        let tail = String(xml[svcRange.lowerBound...])
        guard let ctrl = Self.tag(tail, "controlURL") else { diag("no controlURL \(name)"); return }
        let base = Self.tag(xml, "URLBase").flatMap { URL(string: $0) } ?? url
        guard let control = URL(string: ctrl, relativeTo: base)?.absoluteURL else { return }
        var rendering: URL?
        var renderingVersion = 1
        if let rRange = xml.range(of: "RenderingControl") {
            let rTail = String(xml[rRange.lowerBound...])
            if let rCtrl = Self.tag(rTail, "controlURL") {
                rendering = URL(string: rCtrl, relativeTo: base)?.absoluteURL
            }
            // serviceType is urn:...:RenderingControl:N — some TVs reject
            // the :1 namespace when they advertise :2.
            let head = String(rTail.prefix(40))
            if let colon = head.lastIndex(of: ":"), let v = Int(head[head.index(after: colon)...].prefix(1)) {
                renderingVersion = v
            }
        }
        let dev = Device(id: url.absoluteString, name: name, controlURL: control, renderingURL: rendering, renderingVersion: renderingVersion)
        diag("device \(name) ctrl=\(control.absoluteString)")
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

    func cast(to dev: Device, url: URL, title: String, startAt: Double = 0, subtitleURL: URL? = nil, duration: Double = 0) async {
        casting = dev
        isPaused = false
        castOffset = startAt
        basePosition = startAt
        startedAt = nil
        lastURL = url; lastTitle = title; lastSubtitle = subtitleURL
        let castURL = startAt > 1 ? (URL(string: url.absoluteString + (url.absoluteString.contains("?") ? "&" : "?") + "start=\(Int(startAt))") ?? url) : url
        let meta = "&lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot; xmlns:upnp=&quot;urn:schemas-upnp-org:metadata-1-0/upnp/&quot;&gt;&lt;item id=&quot;0&quot; parentID=&quot;-1&quot; restricted=&quot;1&quot;&gt;&lt;dc:title&gt;\(title)&lt;/dc:title&gt;&lt;upnp:class&gt;object.item.videoItem&lt;/upnp:class&gt;&lt;res protocolInfo=&quot;http-get:*:application/vnd.apple.mpegurl:*&quot;&gt;\(url.absoluteString)&lt;/res&gt;\(subtitleURL.map { "&lt;res protocolInfo=&quot;http-get:*:text/srt:*&quot;&gt;\($0.absoluteString)&lt;/res&gt;" } ?? "")&lt;/item&gt;&lt;/DIDL-Lite&gt;"
        diag("cast \(dev.name) start=\(Int(startAt)) url=\(castURL.absoluteString)")
        await soap(dev, action: "SetAVTransportURI", body: "<InstanceID>0</InstanceID><CurrentURI>\(castURL.absoluteString)</CurrentURI><CurrentURIMetaData>\(meta)</CurrentURIMetaData>")
        await soap(dev, action: "Play", body: "<InstanceID>0</InstanceID><Speed>1</Speed>")
    }
    func pause() async {
        basePosition = position; startedAt = nil; isPaused = true
        if let d = casting { await soap(d, action: "Pause", body: "<InstanceID>0</InstanceID>") }
    }
    func play() async {
        startedAt = Date(); isPaused = false
        if let d = casting { await soap(d, action: "Play", body: "<InstanceID>0</InstanceID><Speed>1</Speed>") }
    }
    func togglePause() async { if isPaused { await play() } else { await pause() } }
    func stop() async {
        // Optimistic (1.0.76): clear casting first so the control page
        // exits immediately; a slow TV must not hold the UI hostage.
        let d = casting; casting = nil; isPaused = false; startedAt = nil
        if let d { await soap(d, action: "Stop", body: "<InstanceID>0</InstanceID>") }
    }
    func seek(seconds: Double) async {
        guard let d = casting else { return }
        let target = max(0, seconds)
        // TVs ignore/mis-handle Seek (1.0.79): re-send trimmed from target.
        if let url = lastURL {
            await cast(to: d, url: url, title: lastTitle, startAt: target, subtitleURL: lastSubtitle)
        }
    }
    func seekBy(_ delta: Double) async { await seek(seconds: position + delta) }

    /// Sync the progress bar with what the TV is actually playing
    /// (user 2026-12-25: 播到哪显示到哪) instead of trusting local elapsed.
    func refreshPosition() async {
        guard let d = casting,
              let rel = await soapValue(d.controlURL, service: "AVTransport:1",
                                        action: "GetPositionInfo",
                                        body: "<InstanceID>0</InstanceID>", tag: "RelTime")
        else { return }
        let parts = rel.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return }
        let relSec = parts[0] * 3600 + parts[1] * 60 + parts[2]
        let state = await soapValue(d.controlURL, service: "AVTransport:1",
                                    action: "GetTransportInfo",
                                    body: "<InstanceID>0</InstanceID>", tag: "CurrentTransportState")
        basePosition = castOffset + relSec
        if state == "PLAYING", !isPaused { startedAt = Date() }
        else if state != "PLAYING" { startedAt = nil }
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
        let next = min(100, max(0, now + delta))
        volume = next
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
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return Self.tag(text, tag)
    }

    private func soap(_ dev: Device, action: String, body: String) async {
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"urn:schemas-upnp-org:service:AVTransport:1\">\(body)</u:\(action)></s:Body></s:Envelope>"
        var req = URLRequest(url: dev.controlURL)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(xml.utf8)
        req.timeoutInterval = 4
        if let (data, resp) = try? await URLSession.shared.data(for: req) {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            diag("soap \(action) http=\(code) \(String(data: data, encoding: .utf8)?.prefix(120) ?? "")")
        } else { diag("soap \(action) fail") }
    }
}
