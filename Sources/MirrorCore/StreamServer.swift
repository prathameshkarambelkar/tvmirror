import Foundation
import Network

/// Serves the live MPEG-TS stream over HTTP to the TV: as one endless "file" for DLNA
/// TVs, and as short HLS segments (`/live.m3u8`) for Google Cast devices.
///
/// Many TV players treat an endless stream badly: they buffer a few MB, hang
/// up, and never return. So the stream is presented as a huge seekable file
/// (Content-Length + byte ranges). Every request just joins the live stream at
/// the next keyframe; "end of file" probes get harmless null packets.
///
/// The stream shows someone's screen, so it isn't open to the whole network: every path
/// starts with a random token that only the TV is told, and once `allowedHosts` is set,
/// connections from other addresses are closed straight away.
public final class StreamServer: @unchecked Sendable {
    /// Random for every session (128 bits, hex).
    public let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    public var path: String { "/\(token)/stream.ts" }
    public var playlistPath: String { "/\(token)/live.m3u8" }
    static let fakeSize: Int64 = 50 * 1024 * 1024 * 1024
    /// Drop to the next keyframe rather than let a slow client build up delay.
    static let maxQueuedBytes = 1_500_000
    /// Open connections allowed at once. TVs use a handful.
    static let maxConnections = 32
    /// How long a client may take to send its request, and to fetch a playlist or segment.
    static let requestTimeout = 10.0, responseTimeout = 60.0

    private let queue = DispatchQueue(label: "tvmirror.server", qos: .userInteractive)
    private var listener: NWListener?
    /// Every open connection, including ones that haven't sent a request yet.
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// The connections that are being sent the endless stream.
    private var clients: [ObjectIdentifier: Client] = [:]
    /// The connections that have sent a complete request.
    private var requested: Set<ObjectIdentifier> = []
    private var _allowedHosts: Set<String>?
    private var refusedHosts: Set<String> = []

    /// Addresses that may connect (the TV's). nil: anyone who knows the token.
    public var allowedHosts: Set<String>? {
        get { queue.sync { _allowedHosts } }
        set { queue.sync { _allowedHosts = newValue } }
    }

    /// Called (on the server queue) when a viewer joins and needs a keyframe.
    public var onViewerJoined: (() -> Void)?
    /// The MIME type the TV accepted for the stream (TVs differ: video/mpeg, video/MP2T, …).
    private var _contentType = "video/mpeg"
    public var contentType: String {
        get { queue.sync { _contentType } }
        set { queue.sync { _contentType = newValue } }
    }
    public private(set) var port: UInt16 = 0

    // HLS (server queue only): segments are cut at keyframes, about one a second.
    private struct Segment { let seq: Int; let seconds: Double; let data: Data }
    private var segments: [Segment] = []
    private var building = Data()
    private var buildingStart: UInt64?
    private var nextSeq = 0
    private var lastHLSRequest: DispatchTime?
    /// Cut HLS segments (Google Cast). Off for DLNA, so no memory is spent on them.
    public var hlsEnabled = false
    /// How many finished segments to keep (each ~1 s of video).
    public nonisolated(unsafe) static var maxSegments = 12
    private var hlsJoined = false

    // Stats and padding bookkeeping (server queue only).
    private var bytesBroadcast: Int64 = 0
    private var padTimer: DispatchSourceTimer?
    private var padStart: DispatchTime = .now()
    private var padBytes: Int64 = 0

    final class Client {
        let conn: NWConnection
        var waitingForKeyframe = true
        /// Too much is queued: gets nothing until it has caught up, then a fresh keyframe.
        var behind = false
        var queued = 0
        /// Bytes still owed for the range it asked for.
        var remaining: Int64
        init(_ c: NWConnection, remaining: Int64) { conn = c; self.remaining = remaining }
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
            segments.removeAll(); building = Data(); buildingStart = nil
            clients.removeAll()
            for c in connections.values { c.cancel() }
            connections.removeAll()
            requested.removeAll()
            listener?.cancel(); listener = nil
        }
    }

    public var viewerCount: Int {
        queue.sync {
            let hls = lastHLSRequest.map { DispatchTime.now().uptimeNanoseconds - $0.uptimeNanoseconds < 5_000_000_000 } ?? false
            return clients.count + (hls ? 1 : 0)
        }
    }
    /// Complete HLS segments ready to serve.
    public var segmentCount: Int { queue.sync { segments.count } }
    public var totalBytes: Int64 { queue.sync { bytesBroadcast } }

    // MARK: - Broadcasting

    /// Send muxed TS data to every viewer. `keyframe` marks a clean join point; `pts90k`
    /// (video only) times the HLS segments.
    public func broadcast(_ data: Data, keyframe: Bool, pts90k: UInt64? = nil) {
        queue.async {
            self.segment(data, keyframe: keyframe, pts: pts90k)
            self.send(data, keyframe: keyframe, isPadding: false)
        }
    }

    private func segment(_ data: Data, keyframe: Bool, pts: UInt64?) {
        guard hlsEnabled else { return }
        if keyframe, let pts {
            if let start = buildingStart {
                let seconds = Double(pts &- start) / 90_000
                if seconds >= 0.9 {
                    segments.append(Segment(seq: nextSeq, seconds: seconds, data: building))
                    nextSeq += 1
                    if segments.count > Self.maxSegments { segments.removeFirst(segments.count - Self.maxSegments) }
                    building = Data()
                    buildingStart = pts
                }
            } else {
                buildingStart = pts
            }
        }
        guard buildingStart != nil else { return }      // nothing before the first keyframe
        building.append(data)
    }

    private func playlist() -> String {
        let live = segments.suffix(6)
        let target = max(2, Int((live.map(\.seconds).max() ?? 1).rounded(.up)))
        var m = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(target)\n"
            + "#EXT-X-MEDIA-SEQUENCE:\(live.first?.seq ?? 0)\n#EXT-X-INDEPENDENT-SEGMENTS\n"
        for seg in live { m += String(format: "#EXTINF:%.3f,\n", seg.seconds) + "seg/\(seg.seq).ts\n" }
        return m
    }

    private func send(_ data: Data, keyframe: Bool, isPadding: Bool) {
        bytesBroadcast += Int64(data.count)
        padBytes += Int64(data.count)
        for (id, c) in clients {
            if c.behind { continue }
            if c.waitingForKeyframe {
                guard keyframe, !isPadding else { continue }
                c.waitingForKeyframe = false
            }
            if c.queued > Self.maxQueuedBytes {
                Log.debug("viewer is behind; skipping to the next keyframe")
                c.behind = true
                c.waitingForKeyframe = true
                continue
            }
            let chunk = Int64(data.count) > c.remaining ? data.prefix(Int(c.remaining)) : data
            c.remaining -= Int64(chunk.count)
            let last = c.remaining == 0
            if last {                           // sent all it asked for: close once it's delivered
                clients[id] = nil
                close(c.conn, after: Self.responseTimeout)
            }
            c.queued += chunk.count
            c.conn.send(content: chunk, completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                c.queued -= chunk.count
                if last { c.conn.cancel(); return }
                if err != nil { self.drop(id); return }
                // Ask for the keyframe only now that it can be sent. Asking while the client is
                // stuck would turn every frame into a keyframe for as long as it stays stuck.
                if c.behind, c.queued <= Self.maxQueuedBytes / 2 {
                    c.behind = false
                    self.onViewerJoined?()
                }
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

    /// Forget a connection that failed or closed.
    private func drop(_ id: ObjectIdentifier) {
        connections.removeValue(forKey: id)?.cancel()
        requested.remove(id)
        guard clients.removeValue(forKey: id) != nil else { return }
        Log.write("TV disconnected (\(clients.count) viewer\(clients.count == 1 ? "" : "s"))")
    }

    // MARK: - HTTP

    private func accept(_ conn: NWConnection) {
        let host = endpointHost(conn)
        if let allowed = _allowedHosts, !allowed.contains(host) {
            if refusedHosts.count < 20, refusedHosts.insert(host).inserted {
                Log.write("Refused a connection from \(host): it isn't the TV")
            }
            conn.cancel()
            return
        }
        guard connections.count < Self.maxConnections else { conn.cancel(); return }
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        conn.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.drop(id)
            default: break
            }
        }
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
        close(conn, after: Self.requestTimeout) { [weak self] in self?.requested.contains(id) == false }
    }

    /// Close `conn` after a while if it isn't being sent the endless stream (and `condition`
    /// holds), so idle or stuck connections can't use up the limit.
    private func close(_ conn: NWConnection, after seconds: Double, if condition: @escaping () -> Bool = { true }) {
        let id = ObjectIdentifier(conn)
        queue.asyncAfter(deadline: .now() + seconds) { [weak self, weak conn] in
            guard let self, let conn, self.connections[id] === conn, self.clients[id] == nil, condition() else { return }
            conn.cancel()
        }
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.requested.insert(ObjectIdentifier(conn))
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
        Log.debug("\(method) \(target.replacingOccurrences(of: token, with: "…")) range=\(headers["range"] ?? "-") ua=\(headers["user-agent"] ?? "-")")

        guard target.hasPrefix("/\(token)/") else {
            respond(conn, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }

        let cors = Self.corsHeaders(origin: headers["origin"])
        if cors.isEmpty, let origin = headers["origin"] { Log.write("Web origin not allowed to read the stream: \(origin)") }
        if method == "OPTIONS" {
            respond(conn, "HTTP/1.1 204 No Content\r\n\(cors)Access-Control-Allow-Methods: GET, HEAD\r\n"
                    + "Content-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let segmentPath = "/\(token)/seg/"
        if target.hasPrefix(playlistPath) || target.hasPrefix(segmentPath), method == "GET" || method == "HEAD" {
            let body: Data?, type: String
            if target.hasPrefix(playlistPath) {
                body = Data(playlist().utf8); type = "application/vnd.apple.mpegurl"
            } else {
                let n = Int(target.dropFirst(segmentPath.count).split(separator: ".").first ?? "")
                body = segments.first { $0.seq == n }?.data; type = "video/mp2t"
            }
            if !hlsJoined {
                hlsJoined = true
                Log.write("TV connected from \(endpointHost(conn)) (HLS)")
                onViewerJoined?()
            }
            lastHLSRequest = .now()
            guard let body else {
                respond(conn, "HTTP/1.1 404 Not Found\r\n\(cors)Content-Length: 0\r\nConnection: close\r\n\r\n")
                return
            }
            let h = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(cors)"
                + "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
            respond(conn, h, body: method == "HEAD" ? Data() : body)
            return
        }

        guard target.hasPrefix(path), method == "GET" || method == "HEAD" else {
            respond(conn, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }

        var range: (Int64, Int64)?
        switch Self.parseRange(headers["range"], size: Self.fakeSize) {
        case .whole: range = nil
        case .part(let start, let end): range = (start, end)
        case .unsatisfiable:
            respond(conn, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(Self.fakeSize)\r\n"
                    + "Content-Length: 0\r\nConnection: close\r\n\r\n")
            return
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

        if method == "HEAD" { respond(conn, h); return }

        if let (s, e) = range, s >= Self.fakeSize - 1024 * 1024 * 1024 {
            // The player is reading the "end of the file" to find the duration.
            let n = Int(min(e - s + 1, Int64(TSMuxer.packetSize * 2000)))
            var body = Data(capacity: n)
            while body.count < n { body.append(TSMuxer.endOfFile) }
            respond(conn, h, body: body.prefix(n))
            return
        }

        conn.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        let c = Client(conn, remaining: range.map { $0.1 - $0.0 + 1 } ?? Self.fakeSize)
        clients[ObjectIdentifier(conn)] = c
        Log.write("TV connected from \(endpointHost(conn)) (\(clients.count) viewer\(clients.count == 1 ? "" : "s"))")
        onViewerJoined?()
    }

    enum ByteRange: Equatable { case whole, part(Int64, Int64), unsatisfiable }

    /// A `Range` header for a file of `size` bytes. One range only ("bytes=a-b", "bytes=a-" or
    /// "bytes=-n" for the last n bytes); anything else is ignored, as HTTP allows.
    static func parseRange(_ header: String?, size: Int64) -> ByteRange {
        guard let header, header.lowercased().hasPrefix("bytes=") else { return .whole }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return .whole }
        // Digits only, so a number that doesn't fit is just a very big one.
        func number(_ s: String) -> Int64? { s.isEmpty ? nil : Int64(s) ?? .max }
        switch (number(parts[0]), number(parts[1])) {
        case (nil, nil): return .whole
        case (nil, let last?): return last == 0 ? .unsatisfiable : .part(max(0, size - last), size - 1)
        case (let start?, let end):
            if let end, end < start { return .whole }
            return start >= size ? .unsatisfiable : .part(start, min(end ?? size - 1, size - 1))
        }
    }

    /// Lets the Cast media player (a web page served by Google) read the stream, and no other
    /// website. Empty for any other origin.
    static func corsHeaders(origin: String?) -> String {
        guard let origin, let url = URL(string: origin), url.scheme == "https", let host = url.host?.lowercased(),
              ["gstatic.com", "google.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return "" }
        return "Access-Control-Allow-Origin: https://\(host)\r\nVary: Origin\r\nAccess-Control-Allow-Headers: *\r\n"
    }

    /// Send a complete response, then close.
    private func respond(_ conn: NWConnection, _ head: String, body: Data = Data()) {
        close(conn, after: Self.responseTimeout)
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func endpointHost(_ c: NWConnection) -> String {
        if case let .hostPort(host, _) = c.endpoint { return Self.plainAddress("\(host)") }
        return "?"
    }

    /// "::ffff:192.168.1.5%en0" → "192.168.1.5": without the interface or IPv6 wrapping.
    static func plainAddress(_ s: String) -> String {
        let bare = s.split(separator: "%").first.map(String.init) ?? s
        return bare.lowercased().hasPrefix("::ffff:") && bare.contains(".") ? String(bare.dropFirst(7)) : bare
    }
}
