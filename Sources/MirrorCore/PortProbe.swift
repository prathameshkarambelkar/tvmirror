import Foundation
import Darwin

/// Finding DLNA TVs over plain HTTP, for when SSDP can't be used. iOS blocks multicast for
/// apps without a special entitlement, and many TVs ignore unicast searches, but fetching a
/// TV's description page always works. We look for open TCP ports, then try the usual
/// description paths on them.
enum PortProbe {
    /// Ports TVs commonly serve their UPnP description on (Samsung, Sony, LG/Philips/
    /// Panasonic and other libupnp-based TVs, AwoX, Hisense…). Used for the quick search.
    static let commonPorts: [UInt16] = [7676, 9197, 52323, 49152, 49153, 49154, 49155, 51211, 38400, 55000, 2870, 1150]

    /// Description paths seen on TVs. "/" last: some TVs serve it there.
    static let paths = [
        "/description.xml", "/dmr.xml", "/rootDesc.xml", "/dd.xml", "/aw", "/DeviceDescription.xml",
        "/dmr/SamsungMRDesc.xml", "/MediaRenderer/desc.xml", "/sony/webapi/ssdp/dd.xml",
        "/upnp/desc/aios_device/aios_device.xml", "/xml/device_description.xml", "/dlna/dmr.xml",
        "/udhisapi.dll?content=uuid", "/",
    ]

    struct Target: Hashable { let host: String; let port: UInt16 }

    /// Which of `targets` accept a TCP connection within `timeout`. Runs in batches of
    /// non-blocking connects watched with poll(), so thousands take a second or two.
    /// One host gets smaller batches: some TVs stop answering when hit with a thousand at once.
    static func open(_ targets: [Target], timeout: TimeInterval) -> [Target] {
        raiseFileLimit()
        var lim = rlimit()
        getrlimit(RLIMIT_NOFILE, &lim)
        let oneHost = Set(targets.map(\.host)).count == 1
        let batch = max(64, min(Int(lim.rlim_cur) - 64, oneHost ? 400 : 1000))
        var out: [Target] = []
        var i = 0
        while i < targets.count {
            let chunk = Array(targets[i..<min(i + batch, targets.count)])
            i += batch
            var fds: [(Int32, Target)] = []
            for t in chunk {
                let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                guard fd >= 0 else { continue }
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = t.port.bigEndian
                addr.sin_addr.s_addr = inet_addr(t.host)
                let r = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
                if r == 0 { out.append(t); close(fd); continue }
                if errno != EINPROGRESS { close(fd); continue }
                fds.append((fd, t))
            }
            var pending = fds
            let deadline = Date().addingTimeInterval(timeout)
            while !pending.isEmpty {
                let left = deadline.timeIntervalSinceNow
                if left <= 0 { break }
                var pfds = pending.map { pollfd(fd: $0.0, events: Int16(POLLOUT), revents: 0) }
                let n = poll(&pfds, nfds_t(pfds.count), Int32(left * 1000))
                if n <= 0 { break }
                var still: [(Int32, Target)] = []
                for (k, p) in pfds.enumerated() {
                    if p.revents == 0 { still.append(pending[k]); continue }
                    var err: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(p.fd, SOL_SOCKET, SO_ERROR, &err, &len)
                    if err == 0 { out.append(pending[k].1) }
                    close(p.fd)
                }
                pending = still
            }
            for (fd, _) in pending { close(fd) }
        }
        return out
    }

    /// DLNA renderers at `hosts` on `ports`: open ports first, then the description paths.
    static func renderers(hosts: [String], ports: [UInt16], connectTimeout: TimeInterval) async -> [Renderer] {
        let targets = hosts.flatMap { h in ports.map { Target(host: h, port: $0) } }
        let openTargets = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: open(targets, timeout: connectTimeout)) }
        }
        var found: [Renderer] = []
        await withTaskGroup(of: Renderer?.self) { group in
            for t in openTargets {
                group.addTask {
                    for path in paths {
                        guard let url = URL(string: "http://\(t.host):\(t.port)\(path)") else { continue }
                        if let r = await Discovery.describe(url, timeout: 1.5) { return r }
                    }
                    return nil
                }
            }
            for await r in group { if let r { found.append(r) } }
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0.id).inserted }
    }

    /// iOS starts apps with a low open-file limit (256); allow more for the batches.
    private static func raiseFileLimit() {
        var lim = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &lim) == 0, lim.rlim_cur < 1200 else { return }
        lim.rlim_cur = min(lim.rlim_max, 1200)
        setrlimit(RLIMIT_NOFILE, &lim)
    }
}
