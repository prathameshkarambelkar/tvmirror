import Foundation
import CoreVideo

public struct MirrorOptions: Sendable, Equatable {
    public var source: CaptureSource.Kind
    public var width = 1920
    public var height = 1080
    public var fps = 30
    public var videoBitrate = 10_000_000
    public var audio = true
    /// Displays only: crop to fill the TV instead of showing bars.
    public var fillScreen = true
    public var showCursor = true
    /// Shorter keyframe interval, smaller presentation delay and stream padding.
    public var lowLatency = true
    public var port: UInt16 = 8765

    public init(source: CaptureSource.Kind) { self.source = source }
}

public struct MirrorStats: Sendable {
    public var viewers = 0
    public var megabitsPerSecond = 0.0
    public var framesPerSecond = 0.0
}

/// Capture -> H.264/AAC -> MPEG-TS -> HTTP, and the TV told to play it.
public final class MirrorSession: @unchecked Sendable {
    private var capture: ScreenCapture?
    private var video: H264Encoder?
    private var aac: AACEncoder?
    private var ring: AudioRing?
    private let muxer: TSMuxer
    private let server = StreamServer()
    private var control: RendererControl?

    private let muxQueue = DispatchQueue(label: "tvmirror.mux", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "tvmirror.video", qos: .userInteractive)
    private var videoTimer: DispatchSourceTimer?
    private var audioThread: Thread?
    private let running = Atomic(false)
    private var t0: UInt64 = 0
    private let framesEncoded = Atomic(0)

    private var statsAt = DispatchTime.now()
    private var statsBytes: Int64 = 0
    private var statsFrames = 0

    public private(set) var url: URL?
    public var onError: ((Error) -> Void)?

    public init(lowLatency: Bool = true) {
        muxer = TSMuxer(ptsDelayMs: lowLatency ? 50 : 150)
    }

    public func start(on renderer: Renderer, options o: MirrorOptions, tellTV: Bool = true) async throws {
        Log.write("Starting: \(o.width)×\(o.height) @ \(o.fps) fps, \(o.videoBitrate / 1_000_000) Mbps, "
                  + "audio \(o.audio ? "on" : "off"), low latency \(o.lowLatency ? "on" : "off")")
        guard let ip = localIPAddress(towards: renderer.host) else {
            throw ScreenCapture.error("Can't reach the TV at \(renderer.host). Is it on the same network?")
        }

        let ring = o.audio ? AudioRing() : nil
        self.ring = ring
        let capture = ScreenCapture(audioRing: ring)
        capture.onError = { [weak self] e in self?.onError?(e) }
        try await capture.start(o.source, width: o.width, height: o.height, fps: o.fps,
                                fill: o.fillScreen, showCursor: o.showCursor)
        self.capture = capture

        let video = try H264Encoder(
            width: o.width, height: o.height, fps: o.fps, bitrate: o.videoBitrate,
            keyframeSeconds: o.lowLatency ? 1 : 2
        ) { [weak self] data, pts, key in
            guard let self else { return }
            self.muxQueue.async {
                let ts = self.muxer.video(data, pts: pts, keyframe: key)
                self.server.broadcast(ts, keyframe: key)
            }
        }
        Log.debug("encoder low-latency rate control: \(video.lowLatencyMode)")
        self.video = video
        // Always send an audio track (silent when sound is off): some TVs won't start without one.
        aac = try AACEncoder()

        server.onViewerJoined = { [weak video] in video?.requestKeyframe() }
        try await server.start(preferredPort: o.port)
        if o.lowLatency { server.setPadding(bitsPerSecond: max(o.videoBitrate * 2, 16_000_000)) }

        t0 = DispatchTime.now().uptimeNanoseconds
        running.value = true
        startVideoClock(fps: o.fps)
        startAudioClock()

        let url = URL(string: "http://\(ip):\(server.port)\(StreamServer.path)?s=\(Int(Date().timeIntervalSince1970))")!
        self.url = url
        Log.write("Serving \(url.absoluteString)")
        guard tellTV else { return }
        let control = RendererControl(renderer)
        self.control = control
        await control.play(url, title: "Mac screen")
        Log.write("Playing on \(renderer.name)")
    }

    public func stop() async {
        guard running.value else { return }
        running.value = false
        videoTimer?.cancel(); videoTimer = nil
        await control?.stop()
        await capture?.stop()
        server.stop()
        video?.invalidate()
        capture = nil; video = nil; aac = nil
        Log.write("Stopped")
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
        statsAt = now; statsBytes = bytes; statsFrames = frames
        return s
    }

    private func ticks90k(_ ns: UInt64) -> UInt64 { (ns - t0) * 9 / 100_000 }

    /// Encode the newest captured frame at a steady rate; a still screen just
    /// repeats its last frame, so the TV never waits.
    private func startVideoClock(fps: Int) {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: videoQueue)
        t.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / fps), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in
            guard let self, self.running.value, let pb = self.capture?.latestFrame() else { return }
            self.video?.encode(pb, pts90k: self.ticks90k(DispatchTime.now().uptimeNanoseconds))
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
        let thread = Thread { [weak self] in
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: frame * 2)
            defer { buf.deallocate() }
            var n: UInt64 = 0, emitted: UInt64 = 0
            while let self, self.running.value {
                let due = start + n * frameNs
                let now = DispatchTime.now().uptimeNanoseconds
                if due > now { usleep(useconds_t((due - now) / 1000)) }
                n += 1
                if let ring = self.ring { ring.read(into: buf, frames: frame) }
                else { buf.update(repeating: 0, count: frame * 2) }
                guard let aac = self.aac, let packet = aac.encode(buf) else { continue }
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

/// Tiny lock-protected value.
final class Atomic<T>: @unchecked Sendable {
    private var v: T
    private let lock = NSLock()
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
