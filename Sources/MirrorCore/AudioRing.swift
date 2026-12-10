import Foundation
import CoreVideo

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

    public func append(_ data: UnsafePointer<Float>, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        samples.append(contentsOf: UnsafeBufferPointer(start: data, count: frames * 2))
        let excess = samples.count - maxFrames * 2
        if excess > 0 { samples.removeFirst(excess) }
    }

    /// Fill `out` with `frames` frames, padding with silence if short.
    public func read(into out: UnsafeMutablePointer<Float>, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        let n = min(frames * 2, samples.count)
        samples.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: n) }
        if n < frames * 2 { (out + n).update(repeating: 0, count: frames * 2 - n) }
        samples.removeFirst(n)
    }
}

/// Where MirrorSession gets its pictures: ScreenCaptureKit on the Mac, ReplayKit on iOS.
public protocol FrameSource: AnyObject {
    /// The newest picture, already at the output size (nil until the first one).
    func latestFrame() -> CVPixelBuffer?
    var hasPicture: Bool { get }
    var sourceHidden: Bool { get }
    func stop() async
}

public enum MirrorError {
    public static func make(_ message: String) -> NSError {
        NSError(domain: "TVMirror", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
