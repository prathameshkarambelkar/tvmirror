import Foundation
import Network

/// Bonjour (mDNS) browsing, for Google Cast and AirPlay devices.
enum Bonjour {
    struct Service: Sendable {
        let name: String
        let txt: [String: String]
        let host: String
        let port: UInt16
    }

    /// Browse `type` for `timeout` seconds and resolve each service to an IPv4 address.
    static func browse(_ type: String, timeout: TimeInterval) async -> [Service] {
        let queue = DispatchQueue(label: "tvmirror.bonjour.\(type)")
        let results: [NWBrowser.Result] = await withCheckedContinuation { cont in
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: .tcp)
            final class Box: @unchecked Sendable { var results: Set<NWBrowser.Result> = []; var done = false }
            let box = Box()
            browser.browseResultsChangedHandler = { r, _ in box.results = r }
            browser.stateUpdateHandler = { st in
                if case .failed(let e) = st { Log.debug("bonjour \(type): \(e)") }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                browser.cancel()
                cont.resume(returning: Array(box.results))
            }
        }
        return await withTaskGroup(of: Service?.self) { group in
            for r in results {
                guard case let .service(name, _, _, _) = r.endpoint else { continue }
                var txt: [String: String] = [:]
                if case let .bonjour(record) = r.metadata { txt = record.dictionary }
                group.addTask {
                    guard let (host, port) = await resolve(r.endpoint) else { return nil }
                    return Service(name: name, txt: txt, host: host, port: port)
                }
            }
            var out: [Service] = []
            for await s in group { if let s { out.append(s) } }
            return out
        }
    }

    /// The IPv4 address and port behind a Bonjour service (connects briefly to find out).
    static func resolve(_ endpoint: NWEndpoint) async -> (String, UInt16)? {
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let c = NWConnection(to: endpoint, using: params)
        let queue = DispatchQueue(label: "tvmirror.resolve")
        return await withCheckedContinuation { cont in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            @Sendable func finish(_ v: (String, UInt16)?) {
                guard !once.done else { return }
                once.done = true
                c.cancel()
                cont.resume(returning: v)
            }
            c.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    if case let .hostPort(h, p)? = c.currentPath?.remoteEndpoint {
                        var s = "\(h)"
                        if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
                        finish((s, p.rawValue))
                    } else { finish(nil) }
                case .failed, .cancelled: finish(nil)
                default: break
                }
            }
            c.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) { finish(nil) }
        }
    }
}
