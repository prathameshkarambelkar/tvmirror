import Foundation
import CoreImage
import CoreMedia
import CoreVideo
import QuartzCore
import ReplayKit
import MirrorCore

/// Turns ReplayKit's screen frames (portrait-sized, any rotation) into upright,
/// TV-sized frames: the whole screen, centred, with black bars.
final class ReplayFrameSource: FrameSource, @unchecked Sendable {
    private let width: Int, height: Int
    private let minInterval: Double
    private let context = CIContext(options: [.cacheIntermediates: false, .priorityRequestLow: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    private var pool: CVPixelBufferPool?
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var lastAt = 0.0

    init(width: Int, height: Int, fps: Int) {
        self.width = width
        self.height = height
        minInterval = 1.0 / Double(fps) * 0.9
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
                                attrs as CFDictionary, &pool)
    }

    func push(_ sample: CMSampleBuffer) {
        // ReplayKit can send 60 fps; we only need the encoder's rate.
        let now = CACurrentMediaTime()
        guard now - lastAt >= minInterval, let src = CMSampleBufferGetImageBuffer(sample), let pool else { return }
        lastAt = now

        var orientation = CGImagePropertyOrientation.up
        if let n = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let o = CGImagePropertyOrientation(rawValue: n.uint32Value) {
            // ReplayKit reports which way the device is turned; to stand the picture upright
            // the image must be turned the other way, so left and right swap (else landscape
            // comes out upside down).
            switch o {
            case .left: orientation = .right
            case .right: orientation = .left
            case .leftMirrored: orientation = .rightMirrored
            case .rightMirrored: orientation = .leftMirrored
            default: orientation = o
            }
        }
        var image = CIImage(cvPixelBuffer: src).oriented(orientation)
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return }
        let scale = min(CGFloat(width) / e.width, CGFloat(height) / e.height)
        let w = e.width * scale, h = e.height * scale
        image = image
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: ((CGFloat(width) - w) / 2).rounded(),
                                               y: ((CGFloat(height) - h) / 2).rounded()))
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        image = image.composited(over: CIImage(color: .black).cropped(to: canvas))

        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return }
        context.render(image, to: out, bounds: canvas, colorSpace: colorSpace)
        lock.lock(); latest = out; lock.unlock()
    }

    func latestFrame() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    var hasPicture: Bool { latestFrame() != nil }
    var sourceHidden: Bool { false }
    func stop() async { clear() }

    private func clear() {
        lock.lock(); latest = nil; lock.unlock()
    }
}
