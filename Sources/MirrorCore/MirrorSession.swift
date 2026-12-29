import Foundation
import CoreVideo

public struct MirrorOptions: Sendable, Equatable {
    #if os(macOS)
    public var source: CaptureSource.Kind
    #endif
    public var width = 1920
    public var height = 1080
    public var fps = 30
    public var videoBitrate = 10_000_000
    public var audio = true
    /// Crop the display or window to the TV's shape (16:9) instead of showing bars.
    public var fillScreen = true
    public var showCursor = true
    /// Shorter keyframe interval, smaller presentation delay and stream padding.
    public var lowLatency = true
    /// For TVs that show nothing or stutter: H.264 Main profile, at most 30 fps and 8 Mbps,
    /// no stream padding, and a little more buffering.
    public var compatibility = false
    public var port: UInt16 = 8765

    #if os(macOS)
    public init(source: CaptureSource.Kind) { self.source = source }
    #else
    public init() {}
    #endif
}

public struct MirrorStats: Sendable {
    public var viewers = 0
    public var megabitsPerSecond = 0.0
    public var framesPerSecond = 0.0
    /// No picture has arrived yet (e.g. the window is minimized); the TV gets black meanwhile.
    public var waitingForPicture = false
    /// The mirrored window is minimized or hidden; the TV keeps its last picture.
    public var sourceHidden = false
    /// How long the TV hasn't been reading the stream (0 while it is).
    public var secondsWithoutViewer = 0.0
    /// The TV has read the stream at least once this session.
    public var tvEverConnected = false
}

/// Capture -> H.264/AAC -> MPEG-TS -> HTTP, and the TV told to play it.
public final class MirrorSession: @unchecked Sendable {
    // Used from several threads (start, stop, the clocks, the app's timer): hence @Atomic.
    @Atomic private var capture: FrameSource?
    @Atomic private var video: H264Encoder?
    private var aac: AACEncoder?
    private var ring: AudioRing?
    private let muxer: TSMuxer
    private let server = StreamServer()
    @Atomic private var control: RendererControl?
    @Atomic private var cast: CastControl?

    private let muxQueue = DispatchQueue(label: "tvmirror.mux", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "tvmirror.video", qos: .userInteractive)
    @Atomic private var videoTimer: DispatchSourceTimer?
    private var audioThread: Thread?
    private let running = Atomic(false)
    private let stopped = Atomic(false)
    private var t0: UInt64 = 0
    private let framesEncoded = Atomic(0)
    private var placeholder: CVPixelBuffer?

    private var statsAt = DispatchTime.now()
    private var statsBytes: Int64 = 0
    private var statsFrames = 0
    @Atomic private var lastViewerAt = DispatchTime.now()

    @Atomic private var currentURL: URL?
    @Atomic private var currentRenderer: Renderer?
    public private(set) var url: URL? {
        get { currentURL }
        set { currentURL = newValue }
    }
    /// The TV being played to. Can differ from the one passed to `start` if the TV
    /// restarted and had to be found again.
    public private(set) var renderer: Renderer? {
        get { currentRenderer }
        set { currentRenderer = newValue }
    }
    public var onError: ((Error) -> Void)?

    @Atomic private var everConnected = false
    /// Keeps macOS from napping the app (and the Mac from sleeping) while mirroring.
    @Atomic private var activity: NSObjectProtocol?

    public init(lowLatency: Bool = true, compatibility: Bool = false) {
        muxer = TSMuxer(ptsDelayMs: compatibility ? 300 : lowLatency ? 50 : 150)
    }

    #if os(macOS)
    /// Mirror the display or window in `opts.source` (ScreenCaptureKit).
    public func start(on renderer: Renderer, options opts: MirrorOptions, tellTV: Bool = true) async throws {
        let ring = opts.audio ? AudioRing() : nil
        let capture = ScreenCapture(audioRing: ring)
        capture.onError = { [weak self] e in self?.onError?(e) }
        try await start(on: renderer, options: opts, source: capture, audioRing: ring, tellTV: tellTV) { o in
            try await capture.start(o.source, width: o.width, height: o.height, fps: o.fps,
                                    fill: o.fillScreen, showCursor: o.showCursor)
        }
    }
    #endif

    /// Mirror pictures from any frame source (frames must already be `width`×`height`),
    /// with sound from `audioRing` (48 kHz stereo float). `prepare` runs first, with the
    /// final options, to start the source.
    public func start(on renderer: Renderer, options opts: MirrorOptions, source: FrameSource,
                      audioRing: AudioRing?, tellTV: Bool = true,
                      prepare: ((MirrorOptions) async throws -> Void)? = nil) async throws {
        var o = opts
        // Cast players want plain H.264 Main; HLS needs no padding or low-latency tricks.
        if renderer.isCast { o.compatibility = true }
        if o.compatibility {
            o.fps = min(o.fps, 30)
            o.videoBitrate = min(o.videoBitrate, 8_000_000)
            o.lowLatency = false
        }
        Log.write((o.compatibility ? "[compatibility mode] " : "") + "Starting: \(o.width)×\(o.height) @ \(o.fps) fps, \(o.videoBitrate / 1_000_000) Mbps, "
                  + "audio \(o.audio ? "on" : "off"), low latency \(o.lowLatency ? "on" : "off")")
        guard let ip = localIPAddress(towards: renderer.host) else {
            throw MirrorError.make("Can't reach the TV at \(renderer.host). Is it on the same network?")
        }
        // Without this, App Nap throttles the app as soon as its window is covered (for
        // example by the window being mirrored), and the TV's picture freezes.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
            reason: "Mirroring to a TV")
        do {
            self.ring = o.audio ? audioRing : nil
            self.capture = source
            try await prepare?(o)
            try checkNotStopped()

            let video = try H264Encoder(
                width: o.width, height: o.height, fps: o.fps, bitrate: o.videoBitrate,
                // HLS segments are cut at keyframes: one a second keeps Cast's delay down.
                keyframeSeconds: o.lowLatency || renderer.isCast ? 1 : 2, compatible: o.compatibility
            ) { [weak self] data, pts, key in
                guard let self else { return }
                self.muxQueue.async {
                    let ts = self.muxer.video(data, pts: pts, keyframe: key)
                    self.server.broadcast(ts, keyframe: key, pts90k: pts)
                }
            }
            Log.debug("encoder low-latency rate control: \(video.lowLatencyMode)")
            self.video = video
            placeholder = Self.blackFrame(width: o.width, height: o.height)
            // Always send an audio track (silent when sound is off): some TVs won't start without one.
            aac = try AACEncoder()

            server.onViewerJoined = { [weak self, weak video] in
                video?.requestKeyframe()
                self?.everConnected = true
            }
            server.hlsEnabled = renderer.isCast
            // Without a TV (testing), anyone who has the link may watch.
            if tellTV { server.allowedHosts = Self.addresses(of: renderer) }
            try await server.start(preferredPort: o.port)
            try checkNotStopped()
            if o.lowLatency {
                // Testing knob: TVMIRROR_PAD_MBPS overrides the padding rate.
                let pad = ProcessInfo.processInfo.environment["TVMIRROR_PAD_MBPS"].flatMap(Int.init).map { $0 * 1_000_000 }
                server.setPadding(bitsPerSecond: pad ?? max(o.videoBitrate * 2, 16_000_000))
            }

            t0 = DispatchTime.now().uptimeNanoseconds
            running.value = true
            startVideoClock(fps: o.fps)
            startAudioClock()
            try checkNotStopped()           // stop() may have run just before the clocks started

            let path = renderer.isCast ? server.playlistPath : server.path
            let url = URL(string: "http://\(ip):\(server.port)\(path)")!
            self.url = url
            // The token in the link is what keeps others out: don't put it in the log.
            Log.write("Serving " + (tellTV ? url.absoluteString.replacingOccurrences(of: server.token, with: "…") : url.absoluteString))
            self.renderer = renderer
            guard tellTV else { return }
            try await playOnTV(renderer, url: url)
            try checkNotStopped()
            lastViewerAt = DispatchTime.now()
            watchFirstConnection()
        } catch {
            await teardown()
            throw error
        }
    }

    /// Tell the TV to play the stream, in a format it says it accepts. If it doesn't
    /// answer, it may have restarted on a new port: look for it again and try once more.
    private func playOnTV(_ tv: Renderer, url: URL) async throws {
        if tv.isCast { return try await playOnCast(tv, url: url) }
        var failure = "The TV didn't answer."
        var tv = tv
        attempts: for attempt in 0..<2 {
            if attempt == 1 {
                try checkNotStopped()
                Log.write("\(tv.name): \(failure) Searching for it again")
                let found = await Discovery.find(timeout: 3, alsoTry: [tv.location.absoluteString, tv.host])
                guard let again = Discovery.sameDevice(as: tv, in: found) else { break }
                tv = again
                server.allowedHosts = Self.addresses(of: tv)
                Log.write("Found \(tv.name) again at \(tv.location.host ?? "?"):\(tv.location.port ?? 0)")
            }
            try checkNotStopped()
            let control = RendererControl(tv)
            self.control = control          // so that stop() can reach the TV while it's connecting
            let formats = await control.acceptedFormats()
            let types = RendererControl.streamTypes(forFormats: formats)
            if !formats.isEmpty {
                let ts = formats.contains { f in RendererControl.transportStreamTypes.contains { f.lowercased().contains($0) } }
                Log.write("\(tv.name) lists \(formats.count) formats\(ts ? "" : ", none of them MPEG-TS; trying anyway")")
            }
            let result = await control.play(url, title: "Mac screen", types: types,
                                            isCancelled: { [stopped] in stopped.value }) { [server] mime in
                server.contentType = mime
            }
            if stopped.value {
                await control.stop()        // it may have started after stop() told it to stop
                throw CancellationError()
            }
            switch result {
            case .playing(let mime):
                renderer = tv
                Log.write("Playing on \(tv.name) as \(mime)")
                return
            case .failed(let why):
                failure = why
                // Refused (not silent): the TV is there, so searching again won't help.
                if why != "The TV didn't answer." { break attempts }
            }
        }
        throw MirrorError.make("\(tv.name): \(failure) Make sure it's on and not in a screen-mirroring "
                                  + "or cast input. If it keeps failing, turn on Compatibility mode.")
    }

    /// Google Cast: open the TV's media player on our HLS playlist.
    private func playOnCast(_ tv: Renderer, url: URL) async throws {
        // The player gives up on a playlist that's too short; wait for ~3 s of video.
        for _ in 0..<60 where server.segmentCount < 3 {
            try await Task.sleep(nanoseconds: 100_000_000)
            try checkNotStopped()
        }
        let c = cast ?? CastControl(host: tv.host, port: UInt16(tv.controlURL.port ?? 8009))
        c.onEnded = { why in Log.write("\(tv.name): \(why)") }
        cast = c                            // so that stop() can reach the TV while it's connecting
        let failure = await c.play(url, title: "Mac screen")
        if stopped.value {
            await c.stop()
            throw CancellationError()
        }
        if let why = failure {
            c.close()
            cast = nil
            throw MirrorError.make("\(tv.name): \(why) Make sure the TV is on and on the same network. "
                                      + "If it has a DLNA entry in the list too, try that instead.")
        }
        renderer = tv
        Log.write("Playing on \(tv.name) over Google Cast")
    }

    /// Some TVs accept the stream but only start reading it after another Play.
    private func watchFirstConnection() {
        Task { [weak self] in
            for wait in [10, 15] {
                try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
                guard let self, self.running.value, !self.everConnected, let control = self.control else { return }
                Log.write("The TV accepted the stream but hasn't started reading it; asking it to play again")
                await control.call("Play", "<Speed>1</Speed>", timeout: 10)
            }
        }
    }

    /// Ask the TV to start playing the stream again (after it was stopped with its remote,
    /// switched input, or dropped the connection).
    @discardableResult
    public func resendToTV() async -> Bool {
        guard running.value, let url, let renderer else { return false }
        do {
            try await playOnTV(renderer, url: url)
            lastViewerAt = DispatchTime.now()
            return true
        } catch {
            Log.write(error.localizedDescription)
            return false
        }
    }

    public func stop() async {
        guard !stopped.value else { return }
        stopped.value = true
        await control?.stop()
        await cast?.stop()
        await teardown()
        Log.write("Stopped")
    }

    private func checkNotStopped() throws {
        if stopped.value { throw CancellationError() }
    }

    /// Release everything that was started, however far `start` got. Safe to call twice.
    private func teardown() async {
        running.value = false
        // Take each one out before ending it: start() and stop() can both get here at once.
        // The clocks hold their own references, so nothing is freed while they finish.
        _videoTimer.exchange(nil)?.cancel()
        await _capture.exchange(nil)?.stop()
        server.stop()
        _video.exchange(nil)?.invalidate()
        _cast.exchange(nil)?.close()
        control = nil
        if let a = _activity.exchange(nil) { ProcessInfo.processInfo.endActivity(a) }
    }

    /// Where the TV's requests for the stream can come from.
    static func addresses(of tv: Renderer) -> Set<String> {
        Set([tv.location.host, tv.controlURL.host].compactMap { $0 }.map(StreamServer.plainAddress))
    }

    public func stats() -> MirrorStats {
        let now = DispatchTime.now()
        let dt = Double(now.uptimeNanoseconds - statsAt.uptimeNanoseconds) / 1e9
        let bytes = server.totalBytes, frames = framesEncoded.value
        var s = MirrorStats()
        s.viewers = server.viewerCount
        if dt > 0 {
            s.megabitsPerSecond = Double(bytes - statsBytes) * 8 / dt / 1e6
            s.framesPerSecond = Double(frames - statsFrames) / dt
        }
        if s.viewers > 0 { lastViewerAt = now }
        s.secondsWithoutViewer = Double(now.uptimeNanoseconds - lastViewerAt.uptimeNanoseconds) / 1e9
        s.waitingForPicture = !(capture?.hasPicture ?? true)
        s.sourceHidden = capture?.sourceHidden ?? false
        s.tvEverConnected = everConnected
        statsAt = now; statsBytes = bytes; statsFrames = frames
        return s
    }

    /// A black NV12 frame (video range: Y=16, CbCr=128), sent until the first real picture.
    static func blackFrame(width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attrs, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        for (plane, value) in [(0, UInt8(16)), (1, UInt8(128))] {
            if let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane) {
                memset(base, Int32(value), CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                       * CVPixelBufferGetHeightOfPlane(pb, plane))
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    private func ticks90k(_ ns: UInt64) -> UInt64 { (ns - t0) * 9 / 100_000 }

    /// Encode the newest captured frame at a steady rate; a still screen just
    /// repeats its last frame, so the TV never waits.
    private func startVideoClock(fps: Int) {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: videoQueue)
        t.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / max(1, fps)), leeway: .milliseconds(1))
        let capture = self.capture, video = self.video, placeholder = self.placeholder
        t.setEventHandler { [weak self] in
            // Until the first picture arrives (e.g. a minimized window), send black so the TV keeps playing.
            guard let self, self.running.value,
                  let pb = capture?.latestFrame() ?? placeholder else { return }
            video?.encode(pb, pts90k: self.ticks90k(DispatchTime.now().uptimeNanoseconds))
            self.framesEncoded.value += 1
        }
        t.resume()
        videoTimer = t
    }

    /// One AAC frame every 1024 samples, paced by the same clock as the video,
    /// so sound and picture can't drift apart.
    private func startAudioClock() {
        let frame = AACEncoder.framesPerPacket
        let frameNs = UInt64(frame) * 1_000_000_000 / UInt64(AACEncoder.sampleRate)
        let ticksPerFrame = UInt64(frame) * 90_000 / UInt64(AACEncoder.sampleRate)
        let primingTicks: UInt64 = 2112 * 90_000 / UInt64(AACEncoder.sampleRate)   // AAC encoder delay
        let start = t0
        guard let aac else { return }
        let ring = self.ring
        ring?.dropBacklog()     // sound captured while everything was starting up would play late
        let thread = Thread { [weak self] in
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: frame * 2)
            defer { buf.deallocate() }
            var n: UInt64 = 0, emitted: UInt64 = 0
            while let self, self.running.value {
                let due = start + n * frameNs
                let now = DispatchTime.now().uptimeNanoseconds
                if due > now { usleep(useconds_t((due - now) / 1000)) }
                n += 1
                if let ring { ring.read(into: buf, frames: frame) }
                else { buf.update(repeating: 0, count: frame * 2) }
                guard let packet = aac.encode(buf) else { continue }
                let pts = emitted * ticksPerFrame
                emitted += 1
                guard pts >= primingTicks else { continue }
                let shifted = pts - primingTicks
                self.muxQueue.async {
                    self.server.broadcast(self.muxer.audio(packet, pts: shifted), keyframe: false)
                }
            }
        }
        thread.qualityOfService = .userInteractive
        thread.name = "tvmirror.audio"
        thread.start()
        audioThread = thread
    }
}

/// Tiny lock-protected value, also usable as `@Atomic var`.
@propertyWrapper
final class Atomic<T>: @unchecked Sendable {
    private var v: T
    private let lock = NSLock()
    init(_ v: T) { self.v = v }
    convenience init(wrappedValue: T) { self.init(wrappedValue) }
    var wrappedValue: T {
        get { value }
        set { value = newValue }
    }
    /// Set a new value and return the old one, in one step.
    func exchange(_ new: T) -> T {
        lock.lock(); defer { lock.unlock() }
        let old = v
        v = new
        return old
    }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
