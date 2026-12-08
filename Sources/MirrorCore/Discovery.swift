import Foundation
import Darwin

/// A DLNA / UPnP media renderer (a smart TV, speaker, etc.) found on the network.
public struct Renderer: Identifiable, Hashable, Sendable {
    public let name: String
    public let location: URL
    public let controlURL: URL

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

    public static func find(timeout: TimeInterval = 3) async -> [Renderer] {
        let locations: [URL] = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: ssdpLocations(timeout: timeout))
            }
        }
        var found: [Renderer] = []
        await withTaskGroup(of: Renderer?.self) { group in
            for loc in locations { group.addTask { await describe(loc) } }
            for await r in group { if let r { found.append(r) } }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0.id).inserted }.sorted { $0.name < $1.name }
    }

    public static func ssdpLocations(timeout: TimeInterval) -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(1900).bigEndian
        addr.sin_addr.s_addr = inet_addr("239.255.255.250")
        let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\n"
            + "MX: 2\r\nST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n"
        var sent = 0, lastErr: Int32 = 0
        for _ in 0..<2 {
            let n = msg.withCString { p in
                withUnsafePointer(to: &addr) { ap in
                    ap.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, p, strlen(p), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if n > 0 { sent += 1 } else { lastErr = errno }
        }
        localNetworkBlocked = sent == 0 && (lastErr == EHOSTUNREACH || lastErr == EPERM || lastErr == EACCES)
        if sent == 0 {
            Log.write("Couldn't search the network: \(String(cString: strerror(lastErr)))"
                      + (localNetworkBlocked ? " (Local Network access is probably off for this app)" : ""))
            return []
        }

        var result: [URL] = []
        var buf = [UInt8](repeating: 0, count: 4096)
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0 else { continue }
            let reply = String(decoding: buf[0..<n], as: UTF8.self)
            for line in reply.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("location:") {
                let value = line.dropFirst("location:".count).trimmingCharacters(in: .whitespaces)
                if let url = URL(string: value), !result.contains(url) { result.append(url) }
            }
        }
        return result
    }

    static func describe(_ location: URL) async -> Renderer? {
        var req = URLRequest(url: location)
        req.timeoutInterval = 4
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        let xml = String(decoding: data, as: UTF8.self)
        guard let name = XML.first(xml, "friendlyName") else { return nil }
        let base = XML.first(xml, "URLBase").flatMap(URL.init(string:)) ?? location
        for service in xml.components(separatedBy: "<service>").dropFirst() {
            guard let type = XML.first(service, "serviceType"), type.contains(":service:AVTransport:"),
                  let ctrl = XML.first(service, "controlURL"),
                  let url = URL(string: ctrl, relativeTo: base)?.absoluteURL else { continue }
            return Renderer(name: XML.unescape(name), location: location, controlURL: url)
        }
        return nil
    }
}

enum XML {
    static func first(_ s: String, _ tag: String) -> String? {
        guard let open = s.range(of: "<\(tag)>"),
              let close = s.range(of: "</\(tag)>", range: open.upperBound..<s.endIndex) else { return nil }
        return String(s[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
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
