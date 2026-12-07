import Foundation

/// Drives a renderer through UPnP AVTransport SOAP calls.
public struct RendererControl: Sendable {
    public let renderer: Renderer
    static let avt = "urn:schemas-upnp-org:service:AVTransport:1"

    /// Same flags we send in the HTTP response: a seekable "file" (OP=01),
    /// streaming transfer, no specific DLNA profile (TVs reject mismatches).
    public static let protocolInfo =
        "http-get:*:video/mpeg:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"

    public init(_ renderer: Renderer) { self.renderer = renderer }

    @discardableResult
    public func call(_ action: String, _ args: String = "", timeout: TimeInterval = 6) async -> String? {
        let body = """
        <?xml version="1.0" encoding="utf-8"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\
        <u:\(action) xmlns:u="\(Self.avt)"><InstanceID>0</InstanceID>\(args)</u:\(action)>\
        </s:Body></s:Envelope>
        """
        var req = URLRequest(url: renderer.controlURL)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(Self.avt)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(body.utf8)
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else {
            Log.write("TV did not answer \(action)")
            return nil
        }
        let text = String(decoding: data, as: UTF8.self)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 300 {
            Log.write("TV rejected \(action): HTTP \(http.statusCode)")
            return nil
        }
        return text
    }

    /// Point the TV at `media` and start playback. False if the TV didn't accept the stream
    /// (it's off, or it restarted and now listens on a different port).
    @discardableResult
    public func play(_ media: URL, title: String) async -> Bool {
        await call("Stop")
        let meta = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" \
        xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">\
        <item id="0" parentID="-1" restricted="1"><dc:title>\(XML.escape(title))</dc:title>\
        <upnp:class>object.item.videoItem</upnp:class>\
        <res protocolInfo="\(Self.protocolInfo)">\(XML.escape(media.absoluteString))</res></item></DIDL-Lite>
        """
        // Some TVs only answer SetAVTransportURI after probing the stream.
        let accepted = await call("SetAVTransportURI",
                   "<CurrentURI>\(XML.escape(media.absoluteString))</CurrentURI>"
                   + "<CurrentURIMetaData>\(XML.escape(meta))</CurrentURIMetaData>", timeout: 20)
        guard accepted != nil else { return false }
        await call("Play", "<Speed>1</Speed>", timeout: 20)
        return true
    }

    public func stop() async { await call("Stop", timeout: 3) }

    public func transportState() async -> String? {
        guard let r = await call("GetTransportInfo") else { return nil }
        return XML.first(r, "CurrentTransportState")
    }
}
