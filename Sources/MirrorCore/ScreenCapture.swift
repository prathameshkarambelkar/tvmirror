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

    public var id: String {
        switch kind {
        case .display(let d): return "display-\(d)"
        case .window(let w): return "window-\(w)"
        }
    }

    /// All displays, and all normal on-screen windows of other apps.
    public static func available() async throws -> (displays: [CaptureSource], windows: [CaptureSource]) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let displays = content.displays.enumerated().map { i, d in
            CaptureSource(kind: .display(d.displayID),
                          title: content.displays.count == 1 ? "Entire screen" : "Display \(i + 1)",
                          detail: "\(d.width)×\(d.height)")
        }
        let me = getpid()
        let windows = content.windows
            .filter { w in
                w.windowLayer == 0 && w.isOnScreen && w.frame.width >= 200 && w.frame.height >= 150
                    && w.owningApplication != nil && w.owningApplication?.processID != me
            }
            .map { w in
                let app = w.owningApplication?.applicationName ?? "Window"
                let title = (w.title ?? "").isEmpty ? app : (w.title ?? "")
                return CaptureSource(kind: .window(w.windowID), title: title,
                                     detail: title == app ? "" : app)
            }
            .sorted { ($0.detail, $0.title) < ($1.detail, $1.title) }
        return (displays, windows)
    }
}

/// Thread-safe interleaved stereo float buffer between capture and encoder.
/// Bounded so audio can never drift far behind the picture.
public final class AudioRing: @unchecked Sendable {
    private var samples: [Float] = []
    private let lock = NSLock()
    private let maxFrames: Int

    public init(maxSeconds: Double = 0.25) {
        maxFrames = Int(Double(AACEncoder.sampleRate) * maxSeconds)
        samples.reserveCapacity(maxFrames * 2)
    }

    func append(_ data: UnsafePointer<Float>, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        samples.append(contentsOf: UnsafeBufferPointer(start: data, count: frames * 2))
        let excess = samples.count - maxFrames * 2
        if excess > 0 { samples.removeFirst(excess) }
    }

    /// Fill `out` with `frames` frames, padding with silence if short.
    func read(into out: UnsafeMutablePointer<Float>, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        let n = min(frames * 2, samples.count)
        samples.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: n) }
        if n < frames * 2 { (out + n).update(repeating: 0, count: frames * 2 - n) }
        samples.removeFirst(n)
    }
}

/// ScreenCaptureKit wrapper: keeps the most recent frame and feeds sound into an AudioRing.
public final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private let audioRing: AudioRing?
    private let videoQueue = DispatchQueue(label: "tvmirror.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "tvmirror.capture.audio", qos: .userInteractive)
    public var onError: ((Error) -> Void)?

    public init(audioRing: AudioRing?) {
        self.audioRing = audioRing
    }

    public func start(_ kind: CaptureSource.Kind, width: Int, height: Int, fps: Int,
                      fill: Bool, showCursor: Bool) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange   // what the encoder wants: no conversion
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.queueDepth = 6
        cfg.showsCursor = showCursor
        cfg.preservesAspectRatio = true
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
            if fill {
                // Crop the centre band that matches the output's aspect ratio (e.g. 16:9 from 16:10).
                let dw = CGFloat(display.width), dh = CGFloat(display.height)
                let target = CGFloat(width) / CGFloat(height)
                if dw / dh < target {
                    let h = dw / target
                    cfg.sourceRect = CGRect(x: 0, y: (dh - h) / 2, width: dw, height: h)
                } else {
                    let w = dh * target
                    cfg.sourceRect = CGRect(x: (dw - w) / 2, y: 0, width: w, height: dh)
                }
            }
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw Self.error("That window has closed.")
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
        }

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if audioRing != nil { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        try await s.startCapture()
        stream = s
    }

    public func stop() async {
        try? await stream?.stopCapture()
        stream = nil
        clearFrame()
    }

    private func clearFrame() { lock.lock(); latest = nil; lock.unlock() }

    public func latestFrame() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    public func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard let pb = sb.imageBuffer else { return }
            if let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
               let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
            lock.lock(); latest = pb; lock.unlock()
        case .audio:
            pushAudio(sb)
        default:
            break
        }
    }

    public func stream(_ s: SCStream, didStopWithError error: Error) {
        onError?(error)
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
