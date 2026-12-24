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
    }
    @Published var devices: [Device] = []
    @Published var searching = false
    @Published var casting: Device?
    private var conn: NWConnection?
    private var seen = Set<String>()

    func search() {
        devices = []; seen = []; searching = true
        let host = NWEndpoint.Host("239.255.255.250")
        let port = NWEndpoint.Port(rawValue: 1900)!
        let c = NWConnection(host: host, port: port, using: .udp)
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: urn:schemas-upnp-org:service:AVTransport:1\r\n\r\n"
                c.send(content: Data(msg.utf8), completion: .contentProcessed { _ in })
                Task { @MainActor in self?.receive(c) }
            }
        }
        c.start(queue: .main)
        Task { try? await Task.sleep(nanoseconds: 4_000_000_000); self.searching = false }
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, _ in
            guard let self, let data, let text = String(data: data, encoding: .utf8) else { return }
            if let loc = text.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("location:") }) {
                let urlStr = loc.dropFirst("location:".count).trimmingCharacters(in: .whitespaces)
                if let url = URL(string: urlStr), !self.seen.contains(urlStr) {
                    self.seen.insert(urlStr)
                    Task { await self.loadDevice(url) }
                }
            }
            Task { @MainActor in self.receive(c) }
        }
    }

    private func loadDevice(_ url: URL) async {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let xml = String(data: data, encoding: .utf8) else { return }
        let name = Self.tag(xml, "friendlyName") ?? url.host ?? "电视"
        // find AVTransport service block
        guard let svcRange = xml.range(of: "AVTransport") else { return }
        let tail = String(xml[svcRange.lowerBound...])
        guard let ctrl = Self.tag(tail, "controlURL") else { return }
        let base = Self.tag(xml, "URLBase").flatMap { URL(string: $0) } ?? url
        guard let control = URL(string: ctrl, relativeTo: base)?.absoluteURL else { return }
        let dev = Device(id: url.absoluteString, name: name, controlURL: control)
        if !devices.contains(dev) { devices.append(dev) }
    }

    static func tag(_ xml: String, _ name: String) -> String? {
        guard let a = xml.range(of: "<\(name)>"), let b = xml.range(of: "</\(name)>", range: a.upperBound..<xml.endIndex) else { return nil }
        return String(xml[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cast(to dev: Device, url: URL, title: String) async {
        casting = dev
        let meta = "&lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot; xmlns:upnp=&quot;urn:schemas-upnp-org:metadata-1-0/upnp/&quot;&gt;&lt;item id=&quot;0&quot; parentID=&quot;-1&quot; restricted=&quot;1&quot;&gt;&lt;dc:title&gt;\(title)&lt;/dc:title&gt;&lt;upnp:class&gt;object.item.videoItem&lt;/upnp:class&gt;&lt;res protocolInfo=&quot;http-get:*:application/vnd.apple.mpegurl:*&quot;&gt;\(url.absoluteString)&lt;/res&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;"
        await soap(dev, action: "SetAVTransportURI", body: "<InstanceID>0</InstanceID><CurrentURI>\(url.absoluteString)</CurrentURI><CurrentURIMetaData>\(meta)</CurrentURIMetaData>")
        await soap(dev, action: "Play", body: "<InstanceID>0</InstanceID><Speed>1</Speed>")
    }
    func pause() async { if let d = casting { await soap(d, action: "Pause", body: "<InstanceID>0</InstanceID>") } }
    func play() async { if let d = casting { await soap(d, action: "Play", body: "<InstanceID>0</InstanceID><Speed>1</Speed>") } }
    func stop() async { if let d = casting { await soap(d, action: "Stop", body: "<InstanceID>0</InstanceID>") }; casting = nil }
    func seek(seconds: Double) async {
        guard let d = casting else { return }
        let t = String(format: "%02d:%02d:%02d", Int(seconds)/3600, (Int(seconds)%3600)/60, Int(seconds)%60)
        await soap(d, action: "Seek", body: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(t)</Target>")
    }

    private func soap(_ dev: Device, action: String, body: String) async {
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"urn:schemas-upnp-org:service:AVTransport:1\">\(body)</u:\(action)></s:Body></s:Envelope>"
        var req = URLRequest(url: dev.controlURL)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(xml.utf8)
        _ = try? await URLSession.shared.data(for: req)
    }
}
