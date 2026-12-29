import Foundation
import SwiftUI
import AppKit
import CoreGraphics
import MirrorCore

enum SourceMode: String, CaseIterable, Identifiable {
    case screen = "Screen", window = "Window"
    var id: String { rawValue }
}

enum Resolution: String, CaseIterable, Identifiable {
    case p720 = "720p", p1080 = "1080p"
    var id: String { rawValue }
    var size: (Int, Int) { self == .p720 ? (1280, 720) : (1920, 1080) }
}

enum Quality: String, CaseIterable, Identifiable {
    case balanced = "Balanced", high = "High", ultra = "Ultra"
    var id: String { rawValue }
    func bitrate(for r: Resolution) -> Int {
        let mbps: Double = switch self { case .balanced: 6; case .high: 10; case .ultra: 16 }
        return Int(mbps * (r == .p720 ? 0.6 : 1) * 1_000_000)
    }
}

enum Phase: Equatable { case idle, starting, running, stopping }

@MainActor
final class AppModel: ObservableObject {
    @Published var tvs: [Renderer] = []
    @Published var selectedTV: String? {
        didSet {
            // Keep the saved choice when nothing is selected because that TV is off.
            guard let tv = currentTV else { return }
            defaults.set(tv.name, forKey: "tv")
            defaults.set(tv.id, forKey: "tvID")
            defaults.set(tv.udn, forKey: "tvUDN")
        }
    }
    @Published var searching = false
    /// macOS is blocking network discovery for this app (Local Network permission off).
    @Published var localNetworkBlocked = false
    /// Devices that only support AirPlay (found, but TVMirror can't use them).
    @Published var airPlayOnlyDevices: [String] = []
    @Published var addingTV = false
    @Published var addTVError: String?

    @Published var displays: [CaptureSource] = []
    @Published var windows: [CaptureSource] = []
    @Published var sourceMode: SourceMode = .screen {
        didSet { if sourceMode == .window, phase == .idle { Task { await refreshSources() } } }
    }
    @Published var selectedDisplay: String?
    @Published var selectedWindow: String?
    @Published var canCapture = true
    @Published var captureError: String?

    @Published var audio: Bool { didSet { defaults.set(audio, forKey: "audio") } }
    @Published var fill: Bool { didSet { defaults.set(fill, forKey: "fill") } }
    /// Window mode's own crop setting (off by default: a window usually isn't TV-shaped).
    @Published var fillWindow: Bool { didSet { defaults.set(fillWindow, forKey: "fillWindow") } }
    @Published var showCursor: Bool { didSet { defaults.set(showCursor, forKey: "cursor") } }
    @Published var lowLatency: Bool { didSet { defaults.set(lowLatency, forKey: "lowLatency") } }
    @Published var compatibility: Bool { didSet { defaults.set(compatibility, forKey: "compat") } }
    @Published var resolution: Resolution { didSet { defaults.set(resolution.rawValue, forKey: "res") } }
    @Published var fps: Int { didSet { defaults.set(fps, forKey: "fps") } }
    @Published var quality: Quality { didSet { defaults.set(quality.rawValue, forKey: "quality") } }

    @Published var phase: Phase = .idle
    @Published var status = "Ready"
    @Published var stats: MirrorStats?
    /// The TV stopped reading the stream while mirroring (remote, input change, dropped Wi-Fi).
    var tvNotWatching: Bool { phase == .running && (stats?.secondsWithoutViewer ?? 0) > 8 }
    private var mirroringStatus = ""
    @Published var log: [String] = []

    private var session: MirrorSession?
    private var statsTimer: Timer?
    private let defaults = UserDefaults.standard

    init() {
        defaults.register(defaults: ["audio": true, "fill": true, "cursor": true, "lowLatency": true,
                                     "res": Resolution.p1080.rawValue, "fps": 30, "quality": Quality.high.rawValue])
        audio = defaults.bool(forKey: "audio")
        fill = defaults.bool(forKey: "fill")
        fillWindow = defaults.bool(forKey: "fillWindow")
        showCursor = defaults.bool(forKey: "cursor")
        lowLatency = defaults.bool(forKey: "lowLatency")
        compatibility = defaults.bool(forKey: "compat")
        resolution = Resolution(rawValue: defaults.string(forKey: "res") ?? "") ?? .p1080
        fps = defaults.integer(forKey: "fps")
        quality = Quality(rawValue: defaults.string(forKey: "quality") ?? "") ?? .high
        // Windows come and go while the app is in the background: refresh when it comes back.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .idle, self.canCapture else { return }
                await self.refreshSources()
            }
        }
        Log.handler = { line in
            NSLog("TVMirror: %@", line)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.log.append(line)
                if self.log.count > 200 { self.log.removeFirst(self.log.count - 200) }
            }
        }
    }

    var isActive: Bool { phase != .idle }
    var currentTV: Renderer? { tvs.first { $0.id == selectedTV } }
    var currentSource: CaptureSource? {
        sourceMode == .screen ? displays.first { $0.id == selectedDisplay } : windows.first { $0.id == selectedWindow }
    }
    var canStart: Bool { phase == .idle && currentTV != nil && currentSource != nil }

    /// The TV's name, plus how it's reached when the same TV is listed twice (DLNA and
    /// Google Cast), and its address when two TVs share a name ("Smart TV" is common).
    func label(for tv: Renderer) -> String {
        var label = tv.name
        if tvs.contains(where: { $0.id != tv.id && ($0.host == tv.host || $0.name == tv.name) && $0.isCast != tv.isCast }) || tv.isCast {
            label += " — \(tv.protocolName)"
        }
        if tvs.contains(where: { $0.name == tv.name && $0.host != tv.host }) { label += " (\(tv.host))" }
        return label
    }

    /// Description URLs and addresses of TVs used or added before. Probed directly on every
    /// search, for TVs that don't answer the network-wide search (some don't while playing).
    private var knownTVs: [String] {
        get { defaults.stringArray(forKey: "knownTVs") ?? [] }
        set { defaults.set(Array(newValue.suffix(8)), forKey: "knownTVs") }
    }

    private func remember(_ tv: Renderer) {
        var list = knownTVs.filter { entry in
            let url = URL(string: entry)
            let sameKind = (url?.scheme == "cast") == tv.isCast
            return !(sameKind && url?.host == tv.host) && entry != tv.host
        }
        list.append(tv.location.absoluteString)
        if !tv.isCast { list.append(tv.host) }   // the port can change when the TV restarts
        knownTVs = list
    }

    /// For TVs that never show up in the search (guest networks, mesh Wi-Fi, picky TVs).
    func addTV(address raw: String) async {
        let host = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "http://", with: "").split(separator: "/").first
            .map { String($0.split(separator: ":").first ?? "") } ?? ""
        guard inet_addr(host) != INADDR_NONE, !host.isEmpty else {
            addTVError = "Enter the TV's IP address, like 192.168.1.20."
            return
        }
        addingTV = true
        addTVError = nil
        let found = await Discovery.probe(host: host)
        addingTV = false
        guard let found else {
            addTVError = "No TV answered at \(host) (DLNA or Google Cast). Check the address, and that the TV is on."
            return
        }
        remember(found)
        if !tvs.contains(where: { $0.id == found.id }) { tvs.append(found) }
        selectedTV = found.id
        status = "Ready"
    }

    // MARK: - Discovery

    func refreshAll() async {
        async let t: Void = refreshTVs()
        async let s: Void = refreshSources()
        _ = await (t, s)
    }

    func refreshTVs() async {
        searching = true
        status = "Looking for TVs…"
        let found = await Discovery.find(timeout: 3, alsoTry: knownTVs)
        localNetworkBlocked = found.isEmpty && Discovery.localNetworkBlocked
        airPlayOnlyDevices = Discovery.airPlayOnlyDevices
        tvs = found
        searching = false
        let savedName = defaults.string(forKey: "tv")
        if selectedTV == nil || !found.contains(where: { $0.id == selectedTV }) {
            // If the TV used last isn't there, select none: picking another one here could put
            // the screen on the wrong TV.
            selectedTV = savedName == nil ? found.first?.id
                : Discovery.remembered(id: defaults.string(forKey: "tvID"), udn: defaults.string(forKey: "tvUDN"),
                                       name: savedName, in: found)?.id
        }
        if phase == .idle {
            status = localNetworkBlocked ? "TVMirror isn't allowed to search the network."
                : found.isEmpty ? "No TV found. Make sure it's on and on the same Wi-Fi."
                : selectedTV == nil ? "\(savedName ?? "Your TV") wasn't found. Turn it on, or choose another TV." : "Ready"
        }
    }

    func refreshSources() async {
        do {
            let s = try await CaptureSource.available()
            canCapture = true
            captureError = nil
            displays = s.displays
            windows = s.windows
            if selectedDisplay == nil || !displays.contains(where: { $0.id == selectedDisplay }) {
                selectedDisplay = displays.first?.id
            }
            if selectedWindow == nil || !windows.contains(where: { $0.id == selectedWindow }) {
                selectedWindow = windows.first?.id
            }
        } catch {
            canCapture = false
            captureError = error.localizedDescription
            Log.write("Screen capture unavailable: \(error.localizedDescription) (preflight: \(CGPreflightScreenCaptureAccess()))")
            // Adds TVMirror to the Screen Recording list (and prompts once).
            if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        }
    }

    func openLocalNetworkSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    /// Screen Recording permission only applies after the app restarts.
    func relaunch() {
        let path = Bundle.main.bundleURL.path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }

    // MARK: - Mirroring

    func toggle() {
        if phase == .idle { start() } else if phase == .running || phase == .starting { stop() }
    }

    func start() {
        guard canStart, let tv = currentTV, let source = currentSource else { return }
        var o = MirrorOptions(source: source.kind)
        (o.width, o.height) = resolution.size
        o.fps = fps
        o.videoBitrate = quality.bitrate(for: resolution)
        o.audio = audio
        o.fillScreen = sourceMode == .screen ? fill : fillWindow
        o.showCursor = showCursor
        o.lowLatency = lowLatency
        o.compatibility = compatibility

        let session = MirrorSession(lowLatency: lowLatency, compatibility: compatibility)
        session.onError = { [weak self] e in
            Task { @MainActor in
                guard let self, self.session === session else { return }
                self.stop(status: "Mirroring stopped: \(e.localizedDescription)")
            }
        }
        self.session = session
        phase = .starting
        status = "Connecting to \(tv.name)…"
        Task {
            do {
                try await session.start(on: tv, options: o)
                // Stopped (quit, capture error) while starting: don't come back to life.
                guard self.session === session, phase == .starting else { await session.stop(); return }
                if let found = session.renderer {
                    if found.id != tv.id {
                        // The TV restarted and answers on a new address.
                        tvs = tvs.map { $0.id == tv.id ? found : $0 }
                        selectedTV = found.id
                    }
                    remember(found)
                }
                phase = .running
                mirroringStatus = "Mirroring \(source.title) to \(session.renderer?.name ?? tv.name)"
                status = mirroringStatus
                startStats()
            } catch {
                guard self.session === session, phase == .starting else { return }   // stop() cleans up
                self.session = nil
                phase = .idle
                status = error is CancellationError ? "Ready" : error.localizedDescription
                await refreshSources()
            }
        }
    }

    /// Ask the TV to play the stream again.
    func resendToTV() {
        guard phase == .running, let session else { return }
        status = "Sending to the TV again…"
        Task {
            let ok = await session.resendToTV()
            if self.session === session, phase == .running {
                status = ok ? mirroringStatus : "The TV didn't respond. Is it on?"
            }
        }
    }

    func stop(status final: String = "Ready") {
        guard let session, phase == .running || phase == .starting else { return }
        phase = .stopping
        status = "Stopping…"
        statsTimer?.invalidate(); statsTimer = nil
        Task {
            await session.stop()
            if self.session === session { self.session = nil }
            stats = nil
            phase = .idle
            status = final
            await refreshSources()
        }
    }

    /// Used when quitting: stop the TV before the app goes away.
    func shutdown() async {
        statsTimer?.invalidate()
        await session?.stop()
        session = nil
    }

    private func startStats() {
        statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .running, let s = self.session?.stats() else { return }
                self.stats = s
                if s.waitingForPicture || s.sourceHidden {
                    self.status = s.waitingForPicture
                        ? "Waiting for a picture. If the window is minimized, restore it."
                        : "The window is minimized or hidden. Restore it to update the TV."
                } else if self.tvNotWatching {
                    self.status = s.tvEverConnected ? "The TV isn't playing the stream."
                        : "The TV hasn't started playing. If it stays blank, stop and turn on Compatibility mode."
                } else if self.status != "Sending to the TV again…" {
                    self.status = self.mirroringStatus
                }
            }
        }
    }
}
