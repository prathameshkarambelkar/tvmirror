#if os(macOS)
import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo

/// Something that can be mirrored: a whole display or a single window.
public struct CaptureSource: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case display(CGDirectDisplayID)
        case window(CGWindowID)
    }

    public let kind: Kind
    public let title: String
    public let detail: String
    public enum Visibility: Int, Comparable, Sendable {
        case onScreen, otherSpace, hidden
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }
    /// Windows can be on another Space (full screen, other desktop) or hidden (minimized).
    public let visibility: Visibility
    public var isOnScreen: Bool { visibility == .onScreen }

    public init(kind: Kind, title: String, detail: String, visibility: Visibility = .onScreen) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.visibility = visibility
    }

    public var id: String {
        switch kind {
        case .display(let d): return "display-\(d)"
        case .window(let w): return "window-\(w)"
        }
    }

    /// "App — Title", noting windows that aren't on the current desktop.
    public var label: String {
        let base = detail.isEmpty ? title : "\(detail) — \(title)"
        switch visibility {
        case .onScreen: return base
        case .otherSpace: return "\(base) (full screen or other desktop)"
        case .hidden: return "\(base) (minimized)"
        }
    }

    /// All displays, and the normal windows of other apps, including full-screen
    /// windows and windows on other desktops (those count as "off screen" here).
    public static func available() async throws -> (displays: [CaptureSource], windows: [CaptureSource]) {
        ScreenCapture.connectToWindowServer()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let existing = ScreenCapture.existingWindowIDs()
        let displays = content.displays.enumerated().map { i, d in
            CaptureSource(kind: .display(d.displayID),
                          title: content.displays.count == 1 ? "Entire screen" : "Display \(i + 1)",
                          detail: "\(d.width)×\(d.height)")
        }
        var windows = content.windows
            .compactMap { w -> CaptureSource? in
                let state = ScreenCapture.state(of: w.windowID, existing: existing)
                guard isMirrorable(w), state != .gone else { return nil }
                // Hidden and untitled: an app's private helper window, not something to offer.
                if state == .hidden && (w.title ?? "").isEmpty { return nil }
                let app = w.owningApplication?.applicationName ?? "Window"
                let title = (w.title ?? "").isEmpty ? app : (w.title ?? "")
                let vis: Visibility = state == .hidden ? .hidden : w.isOnScreen ? .onScreen : .otherSpace
                return CaptureSource(kind: .window(w.windowID), title: title,
                                     detail: title == app ? "" : app, visibility: vis)
            }
            .sorted { a, b in
                if a.visibility != b.visibility { return a.visibility < b.visibility }
                return (a.detail.lowercased(), a.title.lowercased()) < (b.detail.lowercased(), b.title.lowercased())
            }
        // Same app and title twice (two "New Tab" windows): number them so they can be told apart.
        var seen: [String: Int] = [:]
        for i in windows.indices {
            let key = windows[i].detail + "\u{1}" + windows[i].title
            seen[key, default: 0] += 1
            if let n = seen[key], n > 1 {
                let w = windows[i]
                windows[i] = CaptureSource(kind: w.kind, title: "\(w.title) (\(n))", detail: w.detail,
                                           visibility: w.visibility)
            }
        }
        return (displays, windows)
    }

    /// A real app window worth offering. Off-screen windows must have a title: apps keep
    /// lots of untitled helper windows (menu bar items, status panels) off screen.
    /// Callers also check `ScreenCapture.state(of:)`: ScreenCaptureKit keeps listing closed
    /// windows (as off screen) for a while.
    static func isMirrorable(_ w: SCWindow) -> Bool {
        guard w.windowLayer == 0, w.frame.width >= 200, w.frame.height >= 150,
              let app = w.owningApplication, app.processID != getpid() else { return false }
        return w.isOnScreen || !(w.title ?? "").isEmpty
    }
    // (Off-screen windows with a title include full-screen windows and windows on other desktops.)
}

/// ScreenCaptureKit wrapper: keeps the most recent frame and feeds sound into an AudioRing.
///
/// It also keeps the capture going through common changes: a window that is replaced by
/// a new one from the same app (full-screen video, tab torn off), a window that resizes or
/// goes full screen, and a display whose resolution changes.
public final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private var config = SCStreamConfiguration()
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var gotFrame = false
    private let audioRing: AudioRing?
    private let videoQueue = DispatchQueue(label: "tvmirror.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "tvmirror.capture.audio", qos: .userInteractive)
    private let watchQueue = DispatchQueue(label: "tvmirror.capture.watch")
    private var watchdog: DispatchSourceTimer?

    private var kind: CaptureSource.Kind = .display(0)
    private var appPID: pid_t = 0              // window mode: the app whose window we show
    private var displaySize = CGSize.zero      // display mode: to notice resolution changes
    private var fill = false
    private var lostSince: Date?               // window mode: when the window went missing
    private var hidden = false                 // window mode: minimized or otherwise not shown
    private var windowSize: CGSize = .zero     // window mode: to keep the picture centred or cropped
    private var recovering = false
    private var streamDied = false
    private let stopped = Atomic(false)

    /// Capture can't continue (window closed for good, display unplugged, permission revoked).
    public var onError: ((Error) -> Void)?

    public init(audioRing: AudioRing?) {
        self.audioRing = audioRing
    }

    /// True once at least one picture has arrived. Stays false for a minimized window.
    public var hasPicture: Bool { lock.lock(); defer { lock.unlock() }; return gotFrame }

    /// Window mode: the window is minimized or hidden, so the TV shows its last picture.
    public var sourceHidden: Bool { watchQueue.sync { hidden } }

    public func start(_ kind: CaptureSource.Kind, width: Int, height: Int, fps: Int,
                      fill: Bool, showCursor: Bool) async throws {
        Self.connectToWindowServer()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange   // what the encoder wants: no conversion
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 6
        cfg.showsCursor = showCursor
        cfg.preservesAspectRatio = true
        cfg.scalesToFit = true                 // a window that resizes or goes full screen still fills the picture
        cfg.ignoreShadowsSingleWindow = true   // no drop shadow around a single window
        cfg.colorSpaceName = CGColorSpace.itur_709
        if audioRing != nil {
            cfg.capturesAudio = true
            cfg.sampleRate = AACEncoder.sampleRate
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = true
        }

        let filter: SCContentFilter
        switch kind {
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw Self.error("That display is no longer connected.")
            }
            // Keep this app's own window off the TV.
            let mine = content.applications.filter { $0.processID == getpid() }
            filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
            displaySize = CGSize(width: display.width, height: display.height)
            if fill { cfg.sourceRect = Self.crop(displaySize, to: CGFloat(width) / CGFloat(height)) }
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw Self.error("That window has closed. Pick another one.")
            }
            appPID = window.owningApplication?.processID ?? 0
            windowSize = window.frame.size
            Self.layOut(cfg, window: windowSize, fill: fill)
            filter = SCContentFilter(desktopIndependentWindow: window)
        }
        self.kind = kind
        self.fill = fill
        self.config = cfg

        let s = try makeStream(filter)
        try await s.startCapture()
        guard adopt(s) else {
            try? await s.stopCapture()
            throw CancellationError()
        }
        startWatchdog()
    }

    public func stop() async {
        let s = endCapture()
        try? await s?.stopCapture()
        clearFrame()
    }

    /// Make `s` the current stream, unless we were stopped while it was starting (then the
    /// caller must stop it, or the screen would go on being captured).
    private func adopt(_ s: SCStream) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped.value else { return false }
        stream = s
        return true
    }

    /// Mark as stopped, end the watchdog, and hand over the stream for stopping.
    private func endCapture() -> SCStream? {
        lock.lock(); defer { lock.unlock() }
        stopped.value = true
        watchdog?.cancel(); watchdog = nil
        defer { stream = nil }
        return stream
    }

    private func clearFrame() { lock.lock(); latest = nil; gotFrame = false; lock.unlock() }

    public func latestFrame() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    private func makeStream(_ filter: SCContentFilter) throws -> SCStream {
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if audioRing != nil { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        return s
    }

    /// The centre band of `size` with the given aspect ratio (e.g. 16:9 out of 16:10).
    static func crop(_ size: CGSize, to target: CGFloat) -> CGRect {
        if size.width / size.height < target {
            let h = size.width / target
            return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
        }
        let w = size.height * target
        return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
    }

    // MARK: - Keeping the capture alive

    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: watchQueue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        lock.lock(); defer { lock.unlock() }
        if stopped.value { t.cancel() } else { watchdog = t }
    }

    private func check() {
        guard !stopped.value, !recovering else { return }
        switch kind {
        case .display(let id):
            guard fill else { return }
            let size = CGDisplayBounds(id).size
            guard size.width > 0, size != displaySize else { return }
            displaySize = size
            config.sourceRect = Self.crop(size, to: CGFloat(config.width) / CGFloat(config.height))
            Log.write("Display resolution changed to \(Int(size.width))×\(Int(size.height)); adjusting the crop")
            stream?.updateConfiguration(config) { e in
                if let e { Log.write("Could not adjust the crop: \(e.localizedDescription)") }
            }
        case .window(let id):
            if !streamDied && Self.state(of: id) == .visible {
                lostSince = nil; hidden = false
                recentre(on: id)
                return
            }
            // Not shown (minimized, closed, or mid full-screen animation). Wait 2 checks,
            // then follow the app's main window if it has one.
            if lostSince == nil { lostSince = Date(); return }
            recovering = true
            Task { [weak self] in
                await self?.followApp()
                self?.watchQueue.async { self?.recovering = false }
            }
        }
    }

    /// Without a destination rect, a window whose shape differs from the TV's sits at the
    /// left of the picture. This keeps it centred, also after it's resized.
    static func centred(_ aspect: CGFloat, inWidth w: Int, height h: Int) -> CGRect {
        guard aspect > 0 else { return CGRect(x: 0, y: 0, width: w, height: h) }
        let W = CGFloat(w), H = CGFloat(h)
        if aspect > W / H {
            let fh = (W / aspect).rounded()
            return CGRect(x: 0, y: ((H - fh) / 2).rounded(), width: W, height: fh)
        }
        let fw = (H * aspect).rounded()
        return CGRect(x: ((W - fw) / 2).rounded(), y: 0, width: fw, height: H)
    }

    /// Window mode: either crop the window's middle to the TV's shape (`fill`), or show
    /// all of it centred with bars.
    static func layOut(_ cfg: SCStreamConfiguration, window size: CGSize, fill: Bool) {
        let tv = CGFloat(cfg.width) / CGFloat(cfg.height)
        if fill, size.width > 0, size.height > 0 {
            cfg.sourceRect = crop(size, to: tv)
            cfg.destinationRect = CGRect(x: 0, y: 0, width: cfg.width, height: cfg.height)
        } else {
            cfg.sourceRect = CGRect(origin: .zero, size: size)
            cfg.destinationRect = centred(size.width / max(size.height, 1), inWidth: cfg.width, height: cfg.height)
        }
    }

    private func recentre(on id: CGWindowID) {
        guard let b = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
                .first?[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b), r.height > 0 else { return }
        guard abs(r.width - windowSize.width) > 1 || abs(r.height - windowSize.height) > 1 else { return }
        windowSize = r.size
        Self.layOut(config, window: r.size, fill: fill)
        stream?.updateConfiguration(config) { e in
            if let e { Log.write("Could not re-centre the window: \(e.localizedDescription)") }
        }
    }

    /// The mirrored window isn't shown any more. Switch to the app's main visible window
    /// (e.g. the new window a browser opens for full-screen video). With none, keep the
    /// last picture on the TV until one appears. Stop only if the app has quit.
    private func followApp() async {
        if kill(appPID, 0) != 0 && errno == ESRCH {
            watchdog?.cancel()
            onError?(Self.error("The app quit."))
            return
        }
        let current: CGWindowID? = { if case .window(let id) = kind { return id }; return nil }()
        let next = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            .windows
            .filter({ $0.owningApplication?.processID == appPID && $0.windowID != current
                      && CaptureSource.isMirrorable($0) && Self.state(of: $0.windowID) == .visible })
            .max(by: { a, b in
                // Prefer on this desktop, then titled (not a transition stand-in), then the biggest.
                if a.isOnScreen != b.isOnScreen { return !a.isOnScreen }
                let at = !(a.title ?? "").isEmpty, bt = !(b.title ?? "").isEmpty
                if at != bt { return !at }
                return a.frame.width * a.frame.height < b.frame.width * b.frame.height
            })
        guard !stopped.value else { return }
        guard let next else {
            let firstTime = watchQueue.sync { () -> Bool in defer { hidden = true }; return !hidden }
            if firstTime { Log.write("The window is minimized or closed; the TV keeps the last picture") }
            return
        }
        let filter = SCContentFilter(desktopIndependentWindow: next)
        let died = watchQueue.sync { () -> Bool in
            windowSize = next.frame.size
            Self.layOut(config, window: windowSize, fill: fill)
            return streamDied
        }
        do {
            if died || stream == nil {
                let s = try makeStream(filter)
                try await s.startCapture()
                guard adopt(s) else { try? await s.stopCapture(); return }
            } else {
                try await stream?.updateContentFilter(filter)
                try await stream?.updateConfiguration(config)
            }
            watchQueue.sync {
                kind = .window(next.windowID)
                lostSince = nil
                hidden = false
                streamDied = false
            }
            Log.write("Now showing \(next.owningApplication?.applicationName ?? "the app")'s window \"\(next.title ?? "")\"")
        } catch {
            Log.write("Could not switch to the app's other window: \(error.localizedDescription)")
        }
    }

    /// A window filter asserts unless this process has a window-server connection,
    /// which command-line tools don't make on their own. Asking for the main display does.
    static func connectToWindowServer() {
        _ = CGMainDisplayID()
    }

    enum WindowState { case visible, hidden, gone }

    /// Every window the window server has, on any Space, shown or not.
    static func existingWindowIDs() -> Set<CGWindowID> {
        let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(info.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
    }

    /// visible: shown on some Space (including full screen). hidden: exists but isn't shown
    /// (minimized, or closed while the app keeps it). gone: closed.
    static func state(of id: CGWindowID, existing: Set<CGWindowID>? = nil) -> WindowState {
        let shown = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]] ?? []).count > 0
        if shown { return .visible }
        return (existing ?? existingWindowIDs()).contains(id) ? .hidden : .gone
    }

    // MARK: - SCStream callbacks

    public func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard let pb = sb.imageBuffer else { return }
            if let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
               let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
            lock.lock(); latest = pb; gotFrame = true; lock.unlock()
        case .audio:
            pushAudio(sb)
        default:
            break
        }
    }

    public func stream(_ s: SCStream, didStopWithError error: Error) {
        guard !stopped.value, s === stream else { return }
        if Self.isUserStop(error) {
            // "Stop Sharing" in the menu bar means stop, not look for another window to show.
            _ = endCapture()
            onError?(Self.error("Screen sharing was stopped in macOS."))
            return
        }
        if case .window = kind {
            // Often just the window closing: the watchdog looks for a replacement.
            Log.write("Window capture stopped (\(error.localizedDescription)); looking for the app's window")
            watchQueue.async { self.streamDied = true; if self.lostSince == nil { self.lostSince = Date() } }
            return
        }
        onError?(error)
    }

    /// The user ended the capture from macOS itself (the screen-sharing menu bar item).
    static func isUserStop(_ error: Error) -> Bool {
        (error as? SCStreamError)?.code == .userStopped
    }

    private func pushAudio(_ sb: CMSampleBuffer) {
        guard let ring = audioRing else { return }
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        var block: CMBlockBuffer?
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: nil, bufferListOut: list.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: 2),
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block)
        guard st == noErr else { return }
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0 else { return }
        var interleaved = [Float](repeating: 0, count: frames * 2)
        if list.count >= 2, let l = list[0].mData?.assumingMemoryBound(to: Float.self),
           let r = list[1].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<frames { interleaved[2 * i] = l[i]; interleaved[2 * i + 1] = r[i] }
        } else if list.count == 1, let p = list[0].mData?.assumingMemoryBound(to: Float.self) {
            let ch = max(1, Int(list[0].mNumberChannels))
            for i in 0..<frames {
                interleaved[2 * i] = p[i * ch]
                interleaved[2 * i + 1] = p[i * ch + (ch > 1 ? 1 : 0)]
            }
        }
        interleaved.withUnsafeBufferPointer { ring.append($0.baseAddress!, frames: frames) }
    }

    static func error(_ message: String) -> NSError {
        NSError(domain: "TVMirror", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

extension ScreenCapture: FrameSource {}
#endif
