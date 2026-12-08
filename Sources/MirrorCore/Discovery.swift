import Foundation
import Darwin

/// A DLNA / UPnP media renderer (a smart TV, speaker, etc.) found on the network.
public struct Renderer: Identifiable, Hashable, Sendable, Codable {
    public let name: String
    public let location: URL
    public let controlURL: URL
    /// The AVTransport service type the device advertises (version 1 or 2).
    public var serviceType: String = "urn:schemas-upnp-org:service:AVTransport:1"
    /// ConnectionManager control URL, used to ask which formats the TV accepts.
    public var connectionManagerURL: URL?
    public var manufacturer: String = ""
    public var model: String = ""

    public var id: String { controlURL.absoluteString }
    public var host: String { location.host ?? "?" }

    public init(name: String, location: URL, controlURL: URL) {
        self.name = name
        self.location = location
        self.controlURL = controlURL
    }
}

/// SSDP discovery of renderers that support UPnP AVTransport.
public enum Discovery {
    /// True when the last search couldn't send anything: macOS blocks it when the app's
    /// Local Network permission is off ("No route to host" for every packet).
    public nonisolated(unsafe) static var localNetworkBlocked = false
    /// Devices seen in the last search that only speak Google Cast (Chromecast), which
    /// TVMirror can't use. Names, for a helpful message.
    public nonisolated(unsafe) static var castOnlyDevices: [String] = []

    /// What we ask for. TVs differ in which of these they answer.
    static let searchTargets = [
        "urn:schemas-upnp-org:device:MediaRenderer:1",
        "urn:schemas-upnp-org:service:AVTransport:1",
        "upnp:rootdevice",
        "urn:dial-multiscreen-org:service:dial:1",   // only to notice Chromecast-only TVs
    ]

    /// Find renderers. `alsoTry` are description URLs or hosts remembered from before
    /// (a TV that doesn't answer multicast, or one added by IP).
    public static func find(timeout: TimeInterval = 3, alsoTry: [String] = []) async -> [Renderer] {
        let replies: [Reply] = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: search(timeout: timeout, unicastHosts: alsoTry.compactMap(hostOnly)))
            }
        }
        var locations = replies.filter { !$0.isDial }.map(\.location)
        for extra in alsoTry {
            if let url = URL(string: extra), url.scheme != nil, !locations.contains(url) { locations.append(url) }
        }
        var found: [Renderer] = []
        await withTaskGroup(of: Renderer?.self) { group in
            for loc in Set(locations) { group.addTask { await describe(loc) } }
            for await r in group { if let r { found.append(r) } }
        }
        var seen = Set<String>()
        found = found.filter { seen.insert($0.id).inserted }.sorted { ($0.name, $0.host) < ($1.name, $1.host) }

        // Chromecast-only: answered the DIAL search but has no renderer at that address.
        let rendererHosts = Set(found.map(\.host))
        var cast: [String] = []
        for r in replies where r.isDial && !rendererHosts.contains(r.location.host ?? "") {
            if let name = await dialName(r.location), !cast.contains(name) { cast.append(name) }
        }
        castOnlyDevices = cast
        return found
    }

    /// Look for a renderer at one address (for "Add TV by IP").
    public static func probe(host: String) async -> Renderer? {
        await find(timeout: 2.5, alsoTry: [host]).first { $0.host == host }
    }

    struct Reply: Hashable { let location: URL; let isDial: Bool }

    static func hostOnly(_ s: String) -> String? {
        if let url = URL(string: s), url.scheme != nil { return url.host }
        return inet_addr(s) == INADDR_NONE ? nil : s
    }

    /// Kept for the command-line tool and older callers.
    public static func ssdpLocations(timeout: TimeInterval) -> [URL] {
        search(timeout: timeout, unicastHosts: []).filter { !$0.isDial }.map(\.location)
    }

    /// M-SEARCH on every network interface (Wi-Fi, Ethernet; a VPN can otherwise grab
    /// multicast), repeated a few times for slow or sleepy TVs, plus unicast to known hosts.
    static func search(timeout: TimeInterval, unicastHosts: [String]) -> [Reply] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var ttl: UInt8 = 4
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        let interfaces = multicastInterfaces()
        var sent = 0, lastErr: Int32 = 0
        func send(_ st: String, to host: String, port: UInt16 = 1900) {
            let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\n"
                + "MX: 2\r\nST: \(st)\r\nUSER-AGENT: macOS/1 UPnP/1.1 TVMirror/1\r\n\r\n"
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr(host)
            let n = msg.withCString { p in
                withUnsafePointer(to: &addr) { ap in
                    ap.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, p, strlen(p), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if n > 0 { sent += 1 } else { lastErr = errno }
        }
        func sendRound() {
            for ifaddr in interfaces.isEmpty ? [in_addr(s_addr: INADDR_ANY)] : interfaces {
                var a = ifaddr
                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &a, socklen_t(MemoryLayout<in_addr>.size))
                for st in searchTargets { send(st, to: "239.255.255.250") }
            }
            for h in unicastHosts { for st in searchTargets.prefix(3) { send(st, to: h) } }
        }

        var replies: [Reply] = []
        var buf = [UInt8](repeating: 0, count: 8192)
        let start = Date()
        var rounds = [0.0, 0.7, 1.6].filter { $0 < timeout }
        while Date().timeIntervalSince(start) < timeout {
            if let next = rounds.first, Date().timeIntervalSince(start) >= next { rounds.removeFirst(); sendRound() }
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0 else { continue }
            let text = String(decoding: buf[0..<n], as: UTF8.self)
            var headers: [String: String] = [:]
            for line in text.components(separatedBy: "\r\n").dropFirst() {
                guard let i = line.firstIndex(of: ":") else { continue }
                headers[line[..<i].lowercased().trimmingCharacters(in: .whitespaces)] =
                    line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
            guard let loc = headers["location"], let url = URL(string: loc), url.host != nil else { continue }
            let st = (headers["st"] ?? headers["nt"] ?? "").lowercased()
            let reply = Reply(location: url, isDial: st.contains("dial-multiscreen"))
            if !replies.contains(reply) { replies.append(reply) }
        }
        localNetworkBlocked = sent == 0 && (lastErr == EHOSTUNREACH || lastErr == EPERM || lastErr == EACCES)
        if sent == 0 {
            Log.write("Couldn't search the network: \(String(cString: strerror(lastErr)))"
                      + (localNetworkBlocked ? " (Local Network access is probably off for this app)" : ""))
        }
        return replies
    }

    /// IPv4 addresses of interfaces that are up, not loopback, and can multicast.
    static func multicastInterfaces() -> [in_addr] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var out: [in_addr] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let f = Int32(p.pointee.ifa_flags)
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
                  f & IFF_UP != 0, f & IFF_LOOPBACK == 0, f & IFF_MULTICAST != 0 else { continue }
            let name = String(cString: p.pointee.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }  // VPNs, AirDrop
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if !out.contains(where: { $0.s_addr == a.s_addr }) { out.append(a) }
        }
        return out
    }

    /// Read a device description and pick out the AVTransport service. Handles embedded
    /// devices (the renderer inside a root device), relative URLs and namespaced XML.
    static func describe(_ location: URL) async -> Renderer? {
        var req = URLRequest(url: location)
        req.timeoutInterval = 4
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode ?? 200 < 300 else { return nil }
        let xml = String(decoding: data, as: UTF8.self)
        let base = XML.first(xml, "URLBase").flatMap(URL.init(string:)) ?? location
        func resolve(_ s: String) -> URL? { URL(string: XML.unescape(s), relativeTo: base)?.absoluteURL }

        var avt: (type: String, url: URL, at: String.Index)?
        var cm: URL?
        for block in XML.blocks(xml, "service") {
            guard let type = XML.first(block.text, "serviceType"), let ctrl = XML.first(block.text, "controlURL"),
                  let url = resolve(ctrl) else { continue }
            if type.contains(":service:AVTransport:"), avt == nil { avt = (type, url, block.start) }
            if type.contains(":service:ConnectionManager:"), cm == nil { cm = url }
        }
        guard let avt else { return nil }
        // The name of the device that owns the AVTransport (the last friendlyName before it).
        let before = String(xml[..<avt.at])
        let name = XML.last(before, "friendlyName") ?? XML.first(xml, "friendlyName") ?? location.host ?? "TV"
        var r = Renderer(name: XML.unescape(name), location: location, controlURL: avt.url)
        r.serviceType = avt.type
        r.connectionManagerURL = cm
        r.manufacturer = XML.unescape(XML.first(xml, "manufacturer") ?? "")
        r.model = XML.unescape(XML.first(xml, "modelName") ?? "")
        return r
    }

    static func dialName(_ location: URL) async -> String? {
        var req = URLRequest(url: location)
        req.timeoutInterval = 2
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return XML.first(String(decoding: data, as: UTF8.self), "friendlyName").map(XML.unescape)
    }
}

enum XML {
    /// Matches <tag>, <tag attr="…"> and <ns:tag …>.
    static func openPattern(_ tag: String) -> String { "<([A-Za-z0-9_]+:)?\(tag)(\\s[^>]*)?>" }
    static func closePattern(_ tag: String) -> String { "</([A-Za-z0-9_]+:)?\(tag)\\s*>" }

    static func first(_ s: String, _ tag: String) -> String? {
        guard let open = s.range(of: openPattern(tag), options: .regularExpression),
              let close = s.range(of: closePattern(tag), options: .regularExpression,
                                  range: open.upperBound..<s.endIndex) else { return nil }
        return String(s[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func last(_ s: String, _ tag: String) -> String? {
        blocks(s, tag).last?.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Every <tag>…</tag> element, with where it starts.
    static func blocks(_ s: String, _ tag: String) -> [(text: String, start: String.Index)] {
        var out: [(String, String.Index)] = []
        var from = s.startIndex
        while let open = s.range(of: openPattern(tag), options: .regularExpression, range: from..<s.endIndex),
              let close = s.range(of: closePattern(tag), options: .regularExpression,
                                  range: open.upperBound..<s.endIndex) {
            out.append((String(s[open.upperBound..<close.lowerBound]), open.lowerBound))
            from = close.upperBound
        }
        return out
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// The address of this Mac on the interface that reaches `host`.
public func localIPAddress(towards host: String) -> String? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var remote = sockaddr_in()
    remote.sin_family = sa_family_t(AF_INET)
    remote.sin_port = in_port_t(1900).bigEndian
    remote.sin_addr.s_addr = inet_addr(host)
    let ok = withUnsafePointer(to: &remote) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard ok == 0 else { return nil }
    var local = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let got = withUnsafeMutablePointer(to: &local) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    guard got == 0 else { return nil }
    return String(cString: inet_ntoa(local.sin_addr))
}
