import Foundation
import CoreVideo

/// Thread-safe interleaved stereo float buffer between capture and encoder.
/// Bounded so audio can never drift far behind the picture. Sound comes in as fast as it's
/// read, so anything left waiting would stay waiting and delay the sound for good: when some
/// has been waiting all through the last few seconds, it's dropped.
public final class AudioRing: @unchecked Sendable {
    private var samples: [Float] = []
    private let lock = NSLock()
    private let maxFrames: Int
    /// What may wait: enough to cover sound arriving in uneven chunks.
    static let cushionFrames = AACEncoder.sampleRate * 40 / 1000
    static let checkFrames = AACEncoder.sampleRate * 5
    private var leastWaiting = Int.max     // fewest frames left after a read, since the last check
    private var sinceCheck = 0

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

    /// Frames waiting to be read.
    var waiting: Int { lock.lock(); defer { lock.unlock() }; return samples.count / 2 }

    /// Drop the oldest sound, keeping only the cushion.
    func dropBacklog() {
        lock.lock(); defer { lock.unlock() }
        samples.removeFirst(max(0, samples.count - Self.cushionFrames * 2))
        leastWaiting = .max; sinceCheck = 0
    }

    /// Fill `out` with `frames` frames, padding with silence if short.
    public func read(into out: UnsafeMutablePointer<Float>, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        let n = min(frames * 2, samples.count)
        samples.withUnsafeBufferPointer { if n > 0, let p = $0.baseAddress { out.update(from: p, count: n) } }
        if n < frames * 2 { (out + n).update(repeating: 0, count: frames * 2 - n) }
        samples.removeFirst(n)

        leastWaiting = min(leastWaiting, samples.count / 2)
        sinceCheck += frames
        if sinceCheck >= Self.checkFrames {
            // This much was never needed.
            samples.removeFirst(max(0, leastWaiting - Self.cushionFrames) * 2)
            leastWaiting = .max; sinceCheck = 0
        }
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
