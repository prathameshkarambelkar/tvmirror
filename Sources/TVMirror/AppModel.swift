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
    @Published var selectedTV: String? { didSet { defaults.set(tvName(selectedTV), forKey: "tv") } }
    @Published var searching = false

    @Published var displays: [CaptureSource] = []
    @Published var windows: [CaptureSource] = []
    @Published var sourceMode: SourceMode = .screen
    @Published var selectedDisplay: String?
    @Published var selectedWindow: String?
    @Published var canCapture = true
    @Published var captureError: String?

    @Published var audio: Bool { didSet { defaults.set(audio, forKey: "audio") } }
    @Published var fill: Bool { didSet { defaults.set(fill, forKey: "fill") } }
    @Published var showCursor: Bool { didSet { defaults.set(showCursor, forKey: "cursor") } }
    @Published var lowLatency: Bool { didSet { defaults.set(lowLatency, forKey: "lowLatency") } }
    @Published var resolution: Resolution { didSet { defaults.set(resolution.rawValue, forKey: "res") } }
    @Published var fps: Int { didSet { defaults.set(fps, forKey: "fps") } }
    @Published var quality: Quality { didSet { defaults.set(quality.rawValue, forKey: "quality") } }

    @Published var phase: Phase = .idle
    @Published var status = "Ready"
    @Published var stats: MirrorStats?
    @Published var log: [String] = []

    private var session: MirrorSession?
    private var statsTimer: Timer?
    private let defaults = UserDefaults.standard

    init() {
        defaults.register(defaults: ["audio": true, "fill": true, "cursor": true, "lowLatency": true,
                                     "res": Resolution.p1080.rawValue, "fps": 30, "quality": Quality.high.rawValue])
        audio = defaults.bool(forKey: "audio")
        fill = defaults.bool(forKey: "fill")
        showCursor = defaults.bool(forKey: "cursor")
        lowLatency = defaults.bool(forKey: "lowLatency")
        resolution = Resolution(rawValue: defaults.string(forKey: "res") ?? "") ?? .p1080
        fps = defaults.integer(forKey: "fps")
        quality = Quality(rawValue: defaults.string(forKey: "quality") ?? "") ?? .high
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

    private func tvName(_ id: String?) -> String? { tvs.first { $0.id == id }?.name }

    // MARK: - Discovery

    func refreshAll() async {
        async let t: Void = refreshTVs()
        async let s: Void = refreshSources()
        _ = await (t, s)
    }

    func refreshTVs() async {
        searching = true
        status = "Looking for TVs…"
        let found = await Discovery.find(timeout: 3)
        tvs = found
        searching = false
        if selectedTV == nil || !found.contains(where: { $0.id == selectedTV }) {
            let remembered = defaults.string(forKey: "tv")
            selectedTV = (found.first { $0.name == remembered } ?? found.first)?.id
        }
        if phase == .idle {
            status = found.isEmpty ? "No TV found. Make sure it's on and on the same Wi-Fi." : "Ready"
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
        if phase == .idle { start() } else if phase == .running { stop() }
    }

    func start() {
        guard canStart, let tv = currentTV, let source = currentSource else { return }
        var o = MirrorOptions(source: source.kind)
        (o.width, o.height) = resolution.size
        o.fps = fps
        o.videoBitrate = quality.bitrate(for: resolution)
        o.audio = audio
        o.fillScreen = fill
        o.showCursor = showCursor
        o.lowLatency = lowLatency

        let session = MirrorSession(lowLatency: lowLatency)
        session.onError = { [weak self] e in
            Task { @MainActor in
                self?.status = "Capture stopped: \(e.localizedDescription)"
                self?.stop()
            }
        }
        self.session = session
        phase = .starting
        status = "Connecting to \(tv.name)…"
        Task {
            do {
                try await session.start(on: tv, options: o)
                phase = .running
                status = "Mirroring \(source.title) to \(tv.name)"
                startStats()
            } catch {
                await session.stop()
                self.session = nil
                phase = .idle
                status = error.localizedDescription
            }
        }
    }

    func stop() {
        guard let session, phase == .running || phase == .starting else { return }
        phase = .stopping
        status = "Stopping…"
        statsTimer?.invalidate(); statsTimer = nil
        Task {
            await session.stop()
            self.session = nil
            stats = nil
            phase = .idle
            status = "Ready"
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
                guard let self, let s = self.session?.stats() else { return }
                self.stats = s
            }
        }
    }
}
