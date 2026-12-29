import Foundation

/// Drives a renderer through UPnP AVTransport (and ConnectionManager) SOAP calls.
public struct RendererControl: Sendable {
    public let renderer: Renderer
    static let connectionManager = "urn:schemas-upnp-org:service:ConnectionManager:1"

    /// Seekable "file" (OP=01), streaming transfer, no specific DLNA profile: TVs reject
    /// a profile name that doesn't match the stream exactly, and accept none at all.
    public static let dlnaFlags = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    public static func protocolInfo(_ mime: String) -> String { "http-get:*:\(mime):\(dlnaFlags)" }
    public static let protocolInfo = protocolInfo("video/mpeg")

    /// Names TVs use for an MPEG transport stream, in the order we prefer them.
    static let transportStreamTypes = ["video/mpeg", "video/mp2t", "video/vnd.dlna.mpeg-tts",
                                       "video/x-mpeg", "video/x-mpeg-ts", "video/mpeg2"]

    public init(_ renderer: Renderer) { self.renderer = renderer }

    public struct Response: Sendable {
        public var body: String?
        public var status = 0
        public var faultCode: Int?
        public var faultText: String?
        public var ok: Bool { body != nil && status < 300 && faultCode == nil }

        /// What went wrong, in words, for the log and the user.
        public var problem: String {
            if body == nil { return "no answer" }
            let meaning: [Int: String] = [
                401: "action not supported", 402: "bad arguments", 501: "action failed",
                701: "not possible right now", 702: "no media", 705: "player is busy",
                714: "format not accepted", 715: "stream couldn't be read", 716: "stream not found",
                718: "bad instance", 719: "DRM error",
            ]
            if let c = faultCode {
                return "error \(c)" + (meaning[c].map { " (\($0))" } ?? "") + (faultText.map { ": \($0)" } ?? "")
            }
            return "HTTP \(status)"
        }
    }

    /// One SOAP call. Never throws: the response says what happened.
    public func soap(_ action: String, _ args: String = "", service: String? = nil, url: URL? = nil,
                     timeout: TimeInterval = 6) async -> Response {
        let service = service ?? renderer.serviceType
        let body = """
        <?xml version="1.0" encoding="utf-8"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\
        <u:\(action) xmlns:u="\(service)">\(args)</u:\(action)>\
        </s:Body></s:Envelope>
        """
        var req = URLRequest(url: url ?? renderer.controlURL)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.setValue("macOS/1 UPnP/1.0 TVMirror/1", forHTTPHeaderField: "User-Agent")
        req.httpBody = Data(body.utf8)
        var r = Response()
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return r }
        let text = String(decoding: data, as: UTF8.self)
        r.body = text
        r.status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if let code = XML.first(text, "errorCode").flatMap({ Int($0) }) {
            r.faultCode = code
            r.faultText = XML.first(text, "errorDescription").map(XML.unescape)
        } else if r.status >= 300 {
            r.faultText = XML.first(text, "faultstring").map(XML.unescape)
        }
        return r
    }

    /// An AVTransport action on instance 0. Returns the reply body, or nil on failure.
    @discardableResult
    public func call(_ action: String, _ args: String = "", timeout: TimeInterval = 6) async -> String? {
        let r = await soap(action, "<InstanceID>0</InstanceID>" + args, timeout: timeout)
        if !r.ok { Log.write("TV: \(action) failed, \(r.problem)") }
        return r.ok ? r.body : nil
    }

    /// The formats the TV says it can play (ConnectionManager GetProtocolInfo → Sink).
    /// Empty if it doesn't say.
    public func acceptedFormats() async -> [String] {
        guard let cm = renderer.connectionManagerURL else { return [] }
        let r = await soap("GetProtocolInfo", service: Self.connectionManager, url: cm, timeout: 4)
        guard r.ok, let sink = r.body.flatMap({ XML.first($0, "Sink") }) else { return [] }
        return XML.unescape(sink).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// MIME types to offer the stream as, best first: the transport-stream names the TV
    /// lists (spelled as the TV spells them), then the common ones as fallbacks.
    public static func streamTypes(forFormats formats: [String]) -> [String] {
        let listed = formats.compactMap { f -> String? in
            let parts = f.split(separator: ":", omittingEmptySubsequences: false)
            return parts.count >= 3 ? String(parts[2]) : nil
        }
        var out: [String] = []
        for want in transportStreamTypes {
            if let m = listed.first(where: { $0.lowercased() == want }), !out.contains(m) { out.append(m) }
        }
        for fallback in ["video/mpeg", "video/mp2t", "video/vnd.dlna.mpeg-tts"]
        where !out.contains(where: { $0.lowercased() == fallback }) { out.append(fallback) }
        return out
    }

    public enum PlayResult: Sendable {
        case playing(mime: String)
        case failed(String)
        public var ok: Bool { if case .playing = self { return true }; return false }
    }

    /// Point the TV at `media` and start playback, trying the ways TVs differ on: the
    /// stream's MIME type, with and without metadata, and a busy player that needs a Stop.
    /// `useType` is called before each try so the server can answer with that type.
    /// Once `isCancelled` says so, the TV isn't told anything more.
    public func play(_ media: URL, title: String, types: [String] = ["video/mpeg"],
                     isCancelled: @Sendable () -> Bool = { false }, useType: @Sendable (String) -> Void = { _ in }) async -> PlayResult {
        await call("Stop", timeout: 4)
        var attempts: [(mime: String, metadata: Bool)] = []
        if let first = types.first { attempts += [(first, true), (first, false)] }
        attempts += types.dropFirst().map { ($0, true) }

        var lastProblem = "no answer"
        var stoppedForBusy = false
        var i = 0
        while i < attempts.count {
            if isCancelled() { return .failed("Cancelled.") }
            let (mime, withMeta) = attempts[i]
            useType(mime)
            let set = await soap("SetAVTransportURI", "<InstanceID>0</InstanceID>"
                + "<CurrentURI>\(XML.escape(media.absoluteString))</CurrentURI>"
                + "<CurrentURIMetaData>\(withMeta ? XML.escape(metadata(media, title: title, mime: mime)) : "")"
                + "</CurrentURIMetaData>", timeout: 20)   // some TVs answer only after probing the stream
            if set.body == nil {
                // No answer at all: the TV is off, or at another address. Don't try every variant.
                return .failed("The TV didn't answer.")
            }
            if !set.ok {
                lastProblem = set.problem
                Log.write("TV refused the stream as \(mime)\(withMeta ? "" : " without metadata"): \(set.problem)")
                if set.faultCode == 705 || set.faultCode == 701, !stoppedForBusy {
                    stoppedForBusy = true                  // busy with something else: stop it, retry the same way
                    await call("Stop", timeout: 4)
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    continue
                }
                i += 1
                continue
            }
            // Accepted. Some TVs need a moment before Play is allowed.
            for attempt in 0..<3 {
                if isCancelled() { return .failed("Cancelled.") }
                let p = await soap("Play", "<InstanceID>0</InstanceID><Speed>1</Speed>", timeout: 20)
                if p.ok { return .playing(mime: mime) }
                lastProblem = p.problem
                if p.faultCode == 701 || p.body == nil, attempt < 2 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                break
            }
            // Play was refused, but many TVs start on their own after SetAVTransportURI.
            Log.write("TV: Play failed (\(lastProblem)); it may still start on its own")
            return .playing(mime: mime)
        }
        return .failed("The TV refused the stream (\(lastProblem)).")
    }

    /// Kept for older callers: true if the TV accepted the stream.
    @discardableResult
    public func play(_ media: URL, title: String) async -> Bool {
        await play(media, title: title, types: ["video/mpeg"]).ok
    }

    func metadata(_ media: URL, title: String, mime: String) -> String {
        """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" \
        xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">\
        <item id="0" parentID="-1" restricted="1"><dc:title>\(XML.escape(title))</dc:title>\
        <upnp:class>object.item.videoItem</upnp:class>\
        <res protocolInfo="\(Self.protocolInfo(mime))">\(XML.escape(media.absoluteString))</res></item></DIDL-Lite>
        """
    }

    public func stop() async { await call("Stop", timeout: 3) }

    public func transportState() async -> String? {
        guard let r = await call("GetTransportInfo") else { return nil }
        return XML.first(r, "CurrentTransportState")
    }
}
