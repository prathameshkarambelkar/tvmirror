import Foundation
import Network

/// Serves the live MPEG-TS stream over HTTP to the TV.
///
/// Many TV players treat an endless stream badly: they buffer a few MB, hang
/// up, and never return. So the stream is presented as a huge seekable file
/// (Content-Length + byte ranges). Every request just joins the live stream at
/// the next keyframe; "end of file" probes get harmless null packets.
public final class StreamServer: @unchecked Sendable {
    public static let path = "/stream.ts"
    static let fakeSize: Int64 = 50 * 1024 * 1024 * 1024
    /// Drop to the next keyframe rather than let a slow client build up delay.
    static let maxQueuedBytes = 1_500_000

    private let queue = DispatchQueue(label: "tvmirror.server", qos: .userInteractive)
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]

    /// Called (on the server queue) when a viewer joins and needs a keyframe.
    public var onViewerJoined: (() -> Void)?
    /// The MIME type the TV accepted for the stream (TVs differ: video/mpeg, video/MP2T, …).
    private var _contentType = "video/mpeg"
    public var contentType: String {
        get { queue.sync { _contentType } }
        set { queue.sync { _contentType = newValue } }
    }
    public private(set) var port: UInt16 = 0

    // Stats and padding bookkeeping (server queue only).
    private var bytesBroadcast: Int64 = 0
    private var padTimer: DispatchSourceTimer?
    private var padStart: DispatchTime = .now()
    private var padBytes: Int64 = 0

    final class Client {
        let conn: NWConnection
        var waitingForKeyframe = true
        var queued = 0
        init(_ c: NWConnection) { conn = c }
    }

    public init() {}

    /// Starts listening; tries `preferredPort` first, then any free port.
    public func start(preferredPort: UInt16) async throws {
        for candidate in [preferredPort, 0] {
            do {
                port = try await listen(on: candidate)
                return
            } catch {
                if candidate == 0 { throw error }
            }
        }
    }

    private func listen(on port: UInt16) async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port) ?? .any)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        return try await withCheckedThrowingContinuation { cont in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()   // state updates arrive on our serial queue
            l.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    self.listener = l
                    cont.resume(returning: l.port?.rawValue ?? port)
                case .failed(let e):
                    once.done = true
                    l.cancel()
                    cont.resume(throwing: e)
                default: break
                }
            }
            l.start(queue: queue)
        }
    }

    public func stop() {
        queue.sync {
            padTimer?.cancel(); padTimer = nil
            for c in clients.values { c.conn.cancel() }
            clients.removeAll()
            listener?.cancel(); listener = nil
        }
    }

    public var viewerCount: Int { queue.sync { clients.count } }
    public var totalBytes: Int64 { queue.sync { bytesBroadcast } }

    // MARK: - Broadcasting

    /// Send muxed TS data to every viewer. `keyframe` marks a clean join point.
    public func broadcast(_ data: Data, keyframe: Bool) {
        queue.async { self.send(data, keyframe: keyframe, isPadding: false) }
    }

    private func send(_ data: Data, keyframe: Bool, isPadding: Bool) {
        bytesBroadcast += Int64(data.count)
        padBytes += Int64(data.count)
        for (id, c) in clients {
            if c.waitingForKeyframe {
                guard keyframe, !isPadding else { continue }
                c.waitingForKeyframe = false
            }
            if c.queued > Self.maxQueuedBytes {
                Log.debug("viewer is behind; skipping to the next keyframe")
                c.waitingForKeyframe = true
                onViewerJoined?()
                continue
            }
            c.queued += data.count
            c.conn.send(content: data, completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                c.queued -= data.count
                if err != nil { self.drop(id) }
            })
        }
    }

    /// Pad the stream with null packets up to `bitsPerSecond` (0 = off).
    /// A constant, higher byte rate fills a TV's byte-sized network buffer
    /// faster, which lowers the delay on screen.
    public func setPadding(bitsPerSecond: Int) {
        queue.async {
            self.padTimer?.cancel(); self.padTimer = nil
            guard bitsPerSecond > 0 else { return }
            self.padStart = .now()
            self.padBytes = 0
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.pad(bitsPerSecond) }
            t.resume()
            self.padTimer = t
        }
    }

    private func pad(_ bps: Int) {
        guard !clients.isEmpty else { padStart = .now(); padBytes = 0; return }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - padStart.uptimeNanoseconds) / 1e9
        let target = Int64(elapsed * Double(bps) / 8)
        var deficit = target - padBytes
        let maxBurst = Int64(Double(bps) / 8 * 0.05)          // never more than 50 ms at once
        if deficit > maxBurst * 4 { padBytes = target - maxBurst; deficit = maxBurst }
        let packets = Int(min(deficit, maxBurst)) / TSMuxer.packetSize
        guard packets > 0 else { return }
        var d = Data(capacity: packets * TSMuxer.packetSize)
        for _ in 0..<packets { d.append(TSMuxer.nullPacket) }
        send(d, keyframe: false, isPadding: true)
    }

    private func drop(_ id: ObjectIdentifier) {
        guard let c = clients.removeValue(forKey: id) else { return }
        c.conn.cancel()
        Log.write("TV disconnected (\(clients.count) viewer\(clients.count == 1 ? "" : "s"))")
    }

    // MARK: - HTTP

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.handle(conn, head: String(decoding: buf[..<end.lowerBound], as: UTF8.self))
            } else if done || err != nil || buf.count > 16_384 {
                conn.cancel()
            } else {
                self.readRequest(conn, buffer: buf)
            }
        }
    }

    private func handle(_ conn: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]), target = String(parts[1])
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") {
                headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        Log.debug("\(method) \(target) range=\(headers["range"] ?? "-") ua=\(headers["user-agent"] ?? "-")")

        guard target.hasPrefix(Self.path), method == "GET" || method == "HEAD" else {
            respond(conn, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", close: true)
            return
        }

        var range: (Int64, Int64)?
        if let r = headers["range"], r.hasPrefix("bytes=") {
            let bounds = r.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int64(bounds.first ?? "") ?? 0
            let end = bounds.count > 1 ? Int64(bounds[1]) ?? (Self.fakeSize - 1) : Self.fakeSize - 1
            range = (start, min(end, Self.fakeSize - 1))
        }

        var h: String
        if let (s, e) = range {
            h = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(s)-\(e)/\(Self.fakeSize)\r\n"
                + "Content-Length: \(e - s + 1)\r\n"
        } else {
            h = "HTTP/1.1 200 OK\r\nContent-Length: \(Self.fakeSize)\r\n"
        }
        h += "Content-Type: \(_contentType)\r\nAccept-Ranges: bytes\r\n"
            + "transferMode.dlna.org: Streaming\r\n"
            + "contentFeatures.dlna.org: \(RendererControl.dlnaFlags)\r\n"
            + "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"

        if method == "HEAD" { respond(conn, h, close: true); return }

        if let (s, e) = range, s >= Self.fakeSize - 1024 * 1024 * 1024 {
            // The player is reading the "end of the file" to find the duration.
            let n = Int(min(e - s + 1, Int64(TSMuxer.packetSize * 2000)))
            var body = Data(capacity: n)
            while body.count < n { body.append(TSMuxer.endOfFile) }
            respond(conn, h, body: body.prefix(n), close: true)
            return
        }

        conn.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        let c = Client(conn)
        clients[ObjectIdentifier(conn)] = c
        Log.write("TV connected from \(endpointHost(conn)) (\(clients.count) viewer\(clients.count == 1 ? "" : "s"))")
        conn.stateUpdateHandler = { [weak self] st in
            if case .failed = st { self?.drop(ObjectIdentifier(conn)) }
            if case .cancelled = st { self?.drop(ObjectIdentifier(conn)) }
        }
        onViewerJoined?()
    }

    private func respond(_ conn: NWConnection, _ head: String, body: Data = Data(), close: Bool) {
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            if close { conn.cancel() }
        })
    }

    private func endpointHost(_ c: NWConnection) -> String {
        if case let .hostPort(host, _) = c.endpoint { return "\(host)" }
        return "?"
    }
}
