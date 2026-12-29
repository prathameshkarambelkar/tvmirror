import Foundation
import Darwin

/// A TV (or speaker, etc.) found on the network: a DLNA / UPnP media renderer, or a
/// Google Cast device (Chromecast, TVs with Chromecast built in).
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
    /// The device's own permanent identity (UPnP UDN, or the Cast device id), when it says.
    /// Names aren't unique ("Smart TV"), and addresses and ports change.
    public var udn: String?

    public var id: String { controlURL.absoluteString }
    public var host: String { location.host ?? "?" }
    /// A Google Cast device (played to over Cast, with an HLS stream) rather than DLNA.
    public var isCast: Bool { controlURL.scheme == "cast" }
    /// "DLNA" or "Google Cast", for telling apart two entries of the same TV.
    public var protocolName: String { isCast ? "Google Cast" : "DLNA" }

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
    /// TVs seen in the last search that only take AirPlay (Apple TV, some Samsung/LG/Sony
    /// TVs). TVMirror can't stream to them, but macOS Screen Mirroring can. Names.
    public nonisolated(unsafe) static var airPlayOnlyDevices: [String] = []

    /// Also ask every address on the local /24 directly. iOS blocks multicast without a
    /// special entitlement, but unicast searches are allowed (UPnP 1.1 TVs answer them).
    public nonisolated(unsafe) static var sweepSubnet: Bool = {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }()

    /// What we ask for. TVs differ in which of these they answer.
    static let searchTargets = [
        "urn:schemas-upnp-org:device:MediaRenderer:1",
        "urn:schemas-upnp-org:service:AVTransport:1",
        "upnp:rootdevice",
    ]

    /// Find renderers. `alsoTry` are description URLs or hosts remembered from before
    /// (a TV that doesn't answer multicast, or one added by IP).
    public static func find(timeout: TimeInterval = 3, alsoTry: [String] = []) async -> [Renderer] {
        await find(timeout: timeout, alsoTry: alsoTry, scanMissing: sweepSubnet)
    }

    /// `scanMissing`: also scan the ports of the last remembered address if it didn't turn up.
    private static func find(timeout: TimeInterval, alsoTry: [String], scanMissing: Bool) async -> [Renderer] {
        async let castFound = findCast(timeout: timeout, alsoTry: alsoTry)
        async let airPlay = Bonjour.browse("_airplay._tcp", timeout: min(timeout, 2.5))
        // Without multicast (iOS), also look for TVs on their usual HTTP ports.
        async let byPort: [Renderer] = sweepSubnet
            ? PortProbe.renderers(hosts: localSubnetHosts(), ports: PortProbe.commonPorts, connectTimeout: 0.5) : []
        let replies: [Reply] = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: search(timeout: timeout, unicastHosts: alsoTry.compactMap(hostOnly),
                                           sweep: sweepSubnet ? localSubnetHosts() : []))
            }
        }
        var locations = replies.map(\.location)
        for extra in alsoTry {
            if let url = URL(string: extra), url.scheme?.hasPrefix("http") == true, !locations.contains(url) {
                locations.append(url)
            }
        }
        var found: [Renderer] = []
        await withTaskGroup(of: Renderer?.self) { group in
            for loc in Set(locations) { group.addTask { await describe(loc) } }
            for await r in group { if let r { found.append(r) } }
        }
        found += await byPort
        // The TV used last (by IP) didn't turn up: its port may have changed, so look at all of
        // that address's ports. Only that one: a TV that's off takes over ten seconds to scan.
        if scanMissing, let host = alsoTry.last(where: { URL(string: $0)?.scheme == nil }).flatMap(hostOnly),
           !found.contains(where: { $0.host == host }), let r = await scanPorts(host: host) {
            found.append(r)
        }
        found += await castFound
        var seen = Set<String>()
        found = found.filter { seen.insert($0.id).inserted }
            .sorted { ($0.name, $0.host, $0.protocolName) < ($1.name, $1.host, $1.protocolName) }

        // AirPlay-only TVs: advertise AirPlay video but nothing TVMirror can use.
        let usable = Set(found.map(\.host))
        var air: [String] = []
        for s in await airPlay where isAirPlayTV(s) && !usable.contains(s.host) && !isThisMac(s.host) {
            if !air.contains(s.name) { air.append(s.name) }
        }
        airPlayOnlyDevices = air.sorted()
        return found
    }

    /// Google Cast devices via Bonjour, plus remembered or typed ones checked directly.
    static func findCast(timeout: TimeInterval, alsoTry: [String]) async -> [Renderer] {
        var out = await Bonjour.browse("_googlecast._tcp", timeout: min(timeout, 2.5)).map { s -> Renderer in
            var r = castRenderer(host: s.host, port: s.port, name: s.txt["fn"] ?? s.name)
            r.model = s.txt["md"] ?? ""
            r.udn = s.txt["id"]
            return r
        }
        let have = Set(out.map(\.id))
        let remembered = alsoTry.compactMap { s -> (String, UInt16, String?)? in
            guard let u = URL(string: s), u.scheme == "cast", let h = u.host else { return nil }
            let name = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "n" }?.value
            return (h, UInt16(u.port ?? 8009), name)
        }
        await withTaskGroup(of: Renderer?.self) { group in
            for (h, p, name) in remembered where !have.contains(castRenderer(host: h, port: p, name: "").id) {
                group.addTask {
                    await CastControl.probe(host: h, port: p) ? castRenderer(host: h, port: p, name: name ?? "Cast device at \(h)") : nil
                }
            }
            for await r in group { if let r { out.append(r) } }
        }
        return out
    }

    public static func castRenderer(host: String, port: UInt16, name: String) -> Renderer {
        var c = URLComponents()
        c.scheme = "cast"; c.host = host; c.port = Int(port)
        let control = c.url!
        c.queryItems = [URLQueryItem(name: "n", value: name)]
        var r = Renderer(name: name, location: c.url!, controlURL: control)
        r.manufacturer = "Google Cast"
        r.serviceType = ""
        return r
    }

    /// An AirPlay receiver that takes video (feature bit 0), and isn't a Mac.
    static func isAirPlayTV(_ s: Bonjour.Service) -> Bool {
        let model = s.txt["model"] ?? s.txt["am"] ?? ""
        if ["Mac", "iMac", "AudioAccessory", "AirPort", "iPad", "iPhone"].contains(where: { model.hasPrefix($0) }) { return false }
        guard let f = (s.txt["features"] ?? s.txt["ft"])?.split(separator: ",").first else { return false }
        let hex = f.lowercased().hasPrefix("0x") ? f.dropFirst(2) : f[...]
        return (UInt64(hex, radix: 16) ?? 0) & 1 == 1
    }

    static func isThisMac(_ host: String) -> Bool {
        multicastInterfaces().contains { String(cString: inet_ntoa($0)) == host }
    }

    /// Look for a TV at one address (for "Add TV by IP"): DLNA first, then Google Cast.
    public static func probe(host: String) async -> Renderer? {
        // scanMissing off: the ports are scanned below, after Cast has had its turn.
        if let r = await find(timeout: 2.5, alsoTry: [host], scanMissing: false).first(where: { $0.host == host && !$0.isCast }) { return r }
        if await CastControl.probe(host: host) { return castRenderer(host: host, port: 8009, name: "Cast device at \(host)") }
        return await scanPorts(host: host)
    }

    /// The TV in `found` that is the same device as `tv`, which stopped answering where it was.
    /// Never matches on the name alone: that could put the screen on someone else's TV.
    public static func sameDevice(as tv: Renderer, in found: [Renderer]) -> Renderer? {
        let others = found.filter { $0.isCast == tv.isCast && $0.id != tv.id }
        if let udn = tv.udn, let r = others.first(where: { $0.udn == udn }) { return r }
        // Same address and name, unless both say who they are and it's a different device.
        return others.first { $0.host == tv.host && $0.name == tv.name && ($0.udn == nil || tv.udn == nil) }
    }

    /// The previously chosen TV among `found`, or nil if it isn't there. `name` is only used
    /// for choices saved before `udn` was, and only when a single TV has that name.
    public static func remembered(id: String?, udn: String?, name: String?, in found: [Renderer]) -> Renderer? {
        if let udn {
            if let r = found.first(where: { $0.udn == udn }) { return r }
            // At the same address, a device that doesn't give its identity (Cast added by IP).
            return found.first { $0.id == id && $0.udn == nil }
        }
        if let r = found.first(where: { $0.id == id }) { return r }
        let named = found.filter { $0.name == name }
        return named.count == 1 ? named[0] : nil
    }

    /// TVs that ignore direct searches: look for their description page, on the usual ports
    /// first, then the range TVs pick a port from.
    private static func scanPorts(host: String) async -> Renderer? {
        if let r = await PortProbe.renderers(hosts: [host], ports: PortProbe.commonPorts, connectTimeout: 1).first { return r }
        return await PortProbe.renderers(hosts: [host], ports: widePorts, connectTimeout: 0.3).first
    }

    /// A description URL typed or pasted in (http://IP:port/path).
    public static func describe(url: URL) async -> Renderer? { await describe(url, timeout: 4) }

    /// Ports beyond the usual ones: a few web ports, then the dynamic range (49152–65535)
    /// that TVs pick their UPnP port from.
    static var widePorts: [UInt16] {
        let common = Set(PortProbe.commonPorts)
        return ([80, 8080, 8000, 8008, 8200, 1400, 2869, 5000, 7000, 8888, 9000, 10247, 16000] + Array(49152...65535))
            .filter { !common.contains($0) }
    }

    struct Reply: Hashable { let location: URL }

    public static func hostOnly(_ s: String) -> String? {
        if let url = URL(string: s), url.scheme != nil { return url.host }
        return inet_addr(s) == INADDR_NONE ? nil : s
    }

    /// Kept for the command-line tool and older callers.
    public static func ssdpLocations(timeout: TimeInterval) -> [URL] {
        search(timeout: timeout, unicastHosts: []).map(\.location)
    }

    /// M-SEARCH on every network interface (Wi-Fi, Ethernet; a VPN can otherwise grab
    /// multicast), repeated a few times for slow or sleepy TVs, plus unicast to known hosts.
    static func search(timeout: TimeInterval, unicastHosts: [String], sweep: [String] = []) -> [Reply] {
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
            for h in sweep { for st in searchTargets.prefix(2) { send(st, to: h) } }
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
            let reply = Reply(location: url)
            if !replies.contains(reply) { replies.append(reply) }
        }
        localNetworkBlocked = sent == 0 && (lastErr == EHOSTUNREACH || lastErr == EPERM || lastErr == EACCES)
        if sent == 0 {
            Log.write("Couldn't search the network: \(String(cString: strerror(lastErr)))"
                      + (localNetworkBlocked ? " (Local Network access is probably off for this app)" : ""))
        }
        return replies
    }

    /// Every other address in this device's /24 on each local network (Wi-Fi, Ethernet).
    static func localSubnetHosts() -> [String] {
        var out: [String] = []
        for a in multicastInterfaces() {
            let ip = UInt32(bigEndian: a.s_addr)
            let base = ip & 0xFFFF_FF00
            for i in 1...254 where base | UInt32(i) != ip {
                out.append(String(cString: inet_ntoa(in_addr(s_addr: (base | UInt32(i)).bigEndian))))
            }
        }
        return out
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
            // VPNs, AirDrop, cellular, hotspot internals
            if ["utun", "awdl", "llw", "pdp_ip", "ipsec", "bridge", "ap"].contains(where: name.hasPrefix) { continue }
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if !out.contains(where: { $0.s_addr == a.s_addr }) { out.append(a) }
        }
        return out
    }

    /// Read a device description and pick out the AVTransport service. Handles embedded
    /// devices (the renderer inside a root device), relative URLs and namespaced XML.
    static func describe(_ location: URL, timeout: TimeInterval = 4) async -> Renderer? {
        var req = URLRequest(url: location)
        req.timeoutInterval = timeout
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
        r.udn = (XML.last(before, "UDN") ?? XML.first(xml, "UDN")).flatMap { $0.isEmpty ? nil : $0 }
        r.connectionManagerURL = cm
        r.manufacturer = XML.unescape(XML.first(xml, "manufacturer") ?? "")
        r.model = XML.unescape(XML.first(xml, "modelName") ?? "")
        return r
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
