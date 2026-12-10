import Foundation
import MirrorCore

/// Settings and status shared between the app and the screen-broadcast extension,
/// through a shared keychain group. The app writes the chosen TV and options; the extension
/// writes how mirroring is going.
final class SharedStore: @unchecked Sendable {
    enum State: String, Codable { case idle, starting, mirroring, failed }

    struct Status: Codable {
        var state: State = .idle
        var message = ""
        var viewers = 0
        var megabitsPerSecond = 0.0
        var tvName = ""
        var updatedAt = Date.distantPast
        /// The extension writes at least once a second while it runs.
        var isLive: Bool { state != .idle && Date().timeIntervalSince(updatedAt) < 4 }
    }

    enum Quality: String, Codable, CaseIterable, Identifiable {
        case hd = "720p", fullHD = "1080p"
        var id: String { rawValue }
        var size: (Int, Int) { self == .hd ? (1280, 720) : (1920, 1080) }
    }

    private let kv = KeychainStore()
    /// False when the shared keychain group isn't set up (signing), so the extension can say why.
    let isShared: Bool

    init() { isShared = kv.isShared }

    private func read<T: Decodable>(_ key: String) -> T? {
        kv.data(key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func write<T: Encodable>(_ key: String, _ value: T?) {
        kv.set(value.flatMap { try? JSONEncoder().encode($0) }, key)
    }

    // MARK: Written by the app

    var selectedTV: Renderer? {
        get { read("selectedTV") }
        set { write("selectedTV", newValue) }
    }
    var quality: Quality {
        get { read("quality") ?? .fullHD }
        set { write("quality", newValue) }
    }
    var audio: Bool {
        get { read("audio") ?? true }
        set { write("audio", newValue) }
    }
    var compatibility: Bool {
        get { read("compat") ?? false }
        set { write("compat", newValue) }
    }
    /// Remembered TV addresses, probed directly on every search.
    var knownTVs: [String] {
        get { read("knownTVs") ?? [] }
        set { write("knownTVs", Array(newValue.suffix(8))) }
    }
    /// Set by the app's Stop button; the extension ends the broadcast when it sees a newer one.
    var stopRequestedAt: Date {
        get { read("stopRequestedAt") ?? .distantPast }
        set { write("stopRequestedAt", newValue) }
    }

    /// Options for MirrorSession from the saved settings.
    func mirrorOptions() -> MirrorOptions {
        var o = MirrorOptions()
        (o.width, o.height) = quality.size
        o.fps = 30
        o.videoBitrate = quality == .hd ? 4_000_000 : 6_000_000
        o.audio = audio
        o.compatibility = compatibility
        o.lowLatency = true
        return o
    }

    // MARK: Written by the extension

    var status: Status {
        get { read("status") ?? Status() }
        set { write("status", newValue) }
    }

    func update(_ change: (inout Status) -> Void) {
        var s = status
        change(&s)
        s.updatedAt = Date()
        status = s
    }

    var log: [String] { read("log") ?? [] }

    func appendLog(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        write("log", Array((log + ["\(f.string(from: Date()))  \(line)"]).suffix(60)))
    }

    func clearLog() { write("log", [String]?.none) }
}
