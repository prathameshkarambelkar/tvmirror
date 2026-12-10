import Foundation
import MirrorCore

/// Settings and status shared between the app and the screen-broadcast extension,
/// through an App Group. The app writes the chosen TV and options; the extension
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

    /// The App Group, from Info.plist (set from the bundle-ID prefix build setting).
    static let groupID = Bundle.main.object(forInfoDictionaryKey: "TVMAppGroup") as? String ?? "group.io.github.tvmirror"

    let defaults: UserDefaults
    /// False when the App Group isn't set up (signing), so the extension can say why.
    let isShared: Bool

    init() {
        if let d = UserDefaults(suiteName: Self.groupID) {
            defaults = d
            isShared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.groupID) != nil
        } else {
            defaults = .standard
            isShared = false
        }
    }

    private func get<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func set<T: Encodable>(_ key: String, _ value: T?) {
        defaults.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }

    // MARK: Written by the app

    var selectedTV: Renderer? {
        get { get("selectedTV") }
        set { set("selectedTV", newValue) }
    }
    var quality: Quality {
        get { Quality(rawValue: defaults.string(forKey: "quality") ?? "") ?? .fullHD }
        set { defaults.set(newValue.rawValue, forKey: "quality") }
    }
    var audio: Bool {
        get { defaults.object(forKey: "audio") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "audio") }
    }
    var compatibility: Bool {
        get { defaults.bool(forKey: "compat") }
        set { defaults.set(newValue, forKey: "compat") }
    }
    /// Remembered TV addresses, probed directly on every search.
    var knownTVs: [String] {
        get { defaults.stringArray(forKey: "knownTVs") ?? [] }
        set { defaults.set(Array(newValue.suffix(8)), forKey: "knownTVs") }
    }
    /// Set by the app's Stop button; the extension ends the broadcast when it sees a newer one.
    var stopRequestedAt: Date {
        get { defaults.object(forKey: "stopRequestedAt") as? Date ?? .distantPast }
        set { defaults.set(newValue, forKey: "stopRequestedAt") }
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
        get { get("status") ?? Status() }
        set { set("status", newValue) }
    }

    func update(_ change: (inout Status) -> Void) {
        var s = status
        change(&s)
        s.updatedAt = Date()
        status = s
    }

    var log: [String] { defaults.stringArray(forKey: "log") ?? [] }

    func appendLog(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        defaults.set(Array((log + ["\(f.string(from: Date()))  \(line)"]).suffix(60)), forKey: "log")
    }

    func clearLog() { defaults.removeObject(forKey: "log") }
}
