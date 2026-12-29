import Foundation
import Network

/// Talks Google Cast (CastV2) to a Chromecast or a TV with Chromecast built in:
/// TLS on port 8009, length-prefixed protobuf `CastMessage`s carrying JSON.
/// Launches the Default Media Receiver and has it play our live HLS stream.
public final class CastControl: @unchecked Sendable {
    static let defaultMediaReceiver = "CC1AD845"
    static let nsConnection = "urn:x-cast:com.google.cast.tp.connection"
    static let nsHeartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    static let nsReceiver = "urn:x-cast:com.google.cast.receiver"
    static let nsMedia = "urn:x-cast:com.google.cast.media"
    static let sender = "sender-tvmirror"

    public let host: String
    public let port: UInt16
    private let queue = DispatchQueue(label: "tvmirror.cast")
    private var conn: NWConnection?
    private var buffer = Data()
    private var requestID = 0
    private var waiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    private var heartbeat: DispatchSourceTimer?
    @Atomic private var transportID: String?
    @Atomic private var sessionID: String?
    private var connected = false

    /// The TV's player went idle with an error, or our app was closed on the TV.
    public var onEnded: ((String) -> Void)?

    public init(host: String, port: UInt16 = 8009) {
        self.host = host
        self.port = port
    }

    // MARK: - Public

    /// Launch the media receiver and play `url` (an HLS playlist). Returns nil on success,
    /// or why it failed.
    public func play(_ url: URL, title: String) async -> String? {
        guard await connect() else { return "The TV didn't answer." }
        send(Self.nsConnection, to: "receiver-0", ["type": "CONNECT"])

        // Reuse the receiver if it's already running (a resend), otherwise launch it.
        var app = await runningApp()
        if app == nil {
            guard let status = await request(Self.nsReceiver, to: "receiver-0",
                                             ["type": "LAUNCH", "appId": Self.defaultMediaReceiver], timeout: 20)
            else { return "The TV didn't open its media player." }
            if (status["type"] as? String) == "LAUNCH_ERROR" {
                return "The TV refused to open its media player (\(status["reason"] as? String ?? "unknown reason"))."
            }
            app = Self.app(in: status)
            if app == nil {
                // Some TVs answer LAUNCH before the app is up; ask again.
                for _ in 0..<5 where app == nil {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    app = await runningApp()
                }
            }
        }
        guard let app else { return "The TV didn't open its media player." }
        transportID = app.transport
        sessionID = app.session
        send(Self.nsConnection, to: app.transport, ["type": "CONNECT"])

        let media: [String: Any] = [
            "contentId": url.absoluteString,
            "contentUrl": url.absoluteString,
            "streamType": "LIVE",
            "contentType": "application/x-mpegURL",
            "hlsSegmentFormat": "ts",
            "hlsVideoSegmentFormat": "mpeg2_ts",
            "metadata": ["metadataType": 0, "title": title],
        ]
        guard let reply = await request(Self.nsMedia, to: app.transport,
                                         ["type": "LOAD", "media": media, "autoplay": true], timeout: 25)
        else { return "The TV's media player didn't answer." }
        switch reply["type"] as? String {
        case "MEDIA_STATUS": return nil
        case "LOAD_FAILED": return "The TV couldn't play the stream."
        case "LOAD_CANCELLED": return "The TV cancelled playback."
        case "INVALID_REQUEST": return "The TV rejected the stream (\(reply["reason"] as? String ?? "invalid request"))."
        default: return nil
        }
    }

    /// Close the media player on the TV and disconnect.
    public func stop() async {
        if sessionID == nil, await connect(timeout: 3) {
            send(Self.nsConnection, to: "receiver-0", ["type": "CONNECT"])
            sessionID = await runningApp()?.session
        }
        if let sessionID, queue.sync(execute: { connected }) {
            _ = await request(Self.nsReceiver, to: "receiver-0", ["type": "STOP", "sessionId": sessionID], timeout: 3)
        }
        close()
    }

    public func close() {
        queue.sync {
            heartbeat?.cancel(); heartbeat = nil
            conn?.cancel(); conn = nil
            connected = false
            for c in waiting.values { c.resume(returning: nil) }
            waiting.removeAll()
        }
    }

    /// Checks that something answers Cast at `host` (for "Add TV by IP"), and its name if it says.
    public static func probe(host: String, port: UInt16 = 8009) async -> Bool {
        let c = CastControl(host: host, port: port)
        defer { c.close() }
        guard await c.connect(timeout: 2.5) else { return false }
        c.send(nsConnection, to: "receiver-0", ["type": "CONNECT"])
        return await c.request(nsReceiver, to: "receiver-0", ["type": "GET_STATUS"], timeout: 3) != nil
    }

    // MARK: - Receiver status

    private func runningApp() async -> (transport: String, session: String)? {
        guard let s = await request(Self.nsReceiver, to: "receiver-0", ["type": "GET_STATUS"], timeout: 5) else { return nil }
        return Self.app(in: s)
    }

    static func app(in status: [String: Any]) -> (transport: String, session: String)? {
        let apps = ((status["status"] as? [String: Any])?["applications"] as? [[String: Any]]) ?? []
        guard let a = apps.first(where: { ($0["appId"] as? String) == defaultMediaReceiver }),
              let t = a["transportId"] as? String, let s = a["sessionId"] as? String else { return nil }
        return (t, s)
    }

    // MARK: - Connection

    private func connect(timeout: TimeInterval = 5) async -> Bool {
        if queue.sync(execute: { connected }) { return true }
        let tls = NWProtocolTLS.Options()
        // Cast devices use self-signed certificates.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, done in done(true) }, queue)
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        let ok: Bool = await withCheckedContinuation { cont in
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            @Sendable func finish(_ v: Bool) {
                guard !once.done else { return }
                once.done = true
                cont.resume(returning: v)
            }
            c.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready: finish(true)
                case .failed, .cancelled:
                    finish(false)
                    self?.lost()
                case .waiting: finish(false)
                default: break
                }
            }
            c.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
        guard ok else { c.cancel(); return false }
        queue.sync {
            conn = c
            connected = true
            buffer.removeAll()
        }
        receive(c)
        startHeartbeat()
        return true
    }

    private func lost() {
        // On the cast queue.
        guard connected else { return }
        connected = false
        heartbeat?.cancel(); heartbeat = nil
        for c in waiting.values { c.resume(returning: nil) }
        waiting.removeAll()
    }

    private func startHeartbeat() {
        queue.sync {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { [weak self] in
                self?.sendOnQueue(Self.nsHeartbeat, to: "receiver-0", ["type": "PING"])
            }
            t.resume()
            heartbeat = t
        }
    }

    private func request(_ ns: String, to dest: String, _ body: [String: Any], timeout: TimeInterval) async -> [String: Any]? {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                guard connected else { cont.resume(returning: nil); return }
                requestID += 1
                let id = requestID
                waiting[id] = cont
                var b = body
                b["requestId"] = id
                sendOnQueue(ns, to: dest, b)
                queue.asyncAfter(deadline: .now() + timeout) { [self] in
                    waiting.removeValue(forKey: id)?.resume(returning: nil)
                }
            }
        }
    }

    private func send(_ ns: String, to dest: String, _ body: [String: Any]) {
        queue.async { self.sendOnQueue(ns, to: dest, body) }
    }

    private func sendOnQueue(_ ns: String, to dest: String, _ body: [String: Any]) {
        guard let conn, let json = try? JSONSerialization.data(withJSONObject: body) else { return }
        let msg = CastProto.encode(source: Self.sender, destination: dest, namespace: ns,
                                   payload: String(decoding: json, as: UTF8.self))
        var frame = Data()
        let n = UInt32(msg.count).bigEndian
        withUnsafeBytes(of: n) { frame.append(contentsOf: $0) }
        frame.append(msg)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data { self.buffer.append(data); self.drain() }
            if done || err != nil { self.lost(); return }
            self.receive(c)
        }
    }

    private func drain() {
        while buffer.count >= 4 {
            let len = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard len < 1_000_000 else { buffer.removeAll(); return }
            guard buffer.count >= 4 + len else { return }
            let msg = buffer.subdata(in: buffer.startIndex + 4..<buffer.startIndex + 4 + len)
            buffer.removeFirst(4 + len)
            guard let m = CastProto.decode(msg),
                  let obj = try? JSONSerialization.jsonObject(with: Data(m.payload.utf8)) as? [String: Any] else { continue }
            handle(m, obj)
        }
    }

    private func handle(_ m: CastProto.Message, _ obj: [String: Any]) {
        let type = obj["type"] as? String ?? ""
        Log.debug("cast ← \(m.namespace.split(separator: ".").last ?? "") \(type)")
        if m.namespace == Self.nsHeartbeat && type == "PING" {
            sendOnQueue(Self.nsHeartbeat, to: m.source, ["type": "PONG"])
            return
        }
        if let id = obj["requestId"] as? Int, id != 0, let c = waiting.removeValue(forKey: id) {
            c.resume(returning: obj)
            return
        }
        // Unsolicited updates: notice when playback ends on the TV.
        if m.namespace == Self.nsConnection && type == "CLOSE" && m.source == transportID {
            onEnded?("The TV closed the media player.")
        } else if type == "RECEIVER_STATUS", sessionID != nil, Self.app(in: obj) == nil {
            onEnded?("Casting was stopped on the TV.")
        } else if type == "MEDIA_STATUS",
                  let s = (obj["status"] as? [[String: Any]])?.first,
                  s["playerState"] as? String == "IDLE", let why = s["idleReason"] as? String, why == "ERROR" {
            onEnded?("The TV's player stopped with an error.")
        }
    }
}

/// Just enough protobuf for `CastMessage` (protocol v1.0, string payloads).
enum CastProto {
    struct Message { var source = "", destination = "", namespace = "", payload = "" }

    static func encode(source: String, destination: String, namespace: String, payload: String) -> Data {
        var d = Data()
        func varint(_ v: Int) { var v = UInt64(v); while v >= 0x80 { d.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }; d.append(UInt8(v)) }
        func string(_ field: Int, _ s: String) { let b = Data(s.utf8); varint(field << 3 | 2); varint(b.count); d.append(b) }
        varint(1 << 3); varint(0)          // protocol_version = CASTV2_1_0
        string(2, source)
        string(3, destination)
        string(4, namespace)
        varint(5 << 3); varint(0)          // payload_type = STRING
        string(6, payload)
        return d
    }

    static func decode(_ data: Data) -> Message? {
        let b = [UInt8](data)
        var i = 0, m = Message()
        func varint() -> Int? {
            var v = 0, shift = 0
            while i < b.count {
                let x = b[i]; i += 1
                v |= Int(x & 0x7F) << shift
                if x < 0x80 { return v }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }
        while i < b.count {
            guard let key = varint() else { return nil }
            switch key & 7 {
            case 0: guard varint() != nil else { return nil }
            case 2:
                guard let n = varint(), n >= 0, n <= b.count - i else { return nil }
                let s = String(decoding: b[i..<i + n], as: UTF8.self)
                i += n
                switch key >> 3 {
                case 2: m.source = s
                case 3: m.destination = s
                case 4: m.namespace = s
                case 6: m.payload = s
                default: break
                }
            case 1: i += 8
            case 5: i += 4
            default: return nil
            }
        }
        return m
    }
}
