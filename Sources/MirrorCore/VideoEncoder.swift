import Foundation
import VideoToolbox

/// Hardware H.264 encoder (VideoToolbox) tuned for low delay:
/// real-time mode, no B-frames, low-latency rate control when available.
/// Emits Annex B access units (AUD + SPS/PPS on keyframes + slices).
public final class H264Encoder: @unchecked Sendable {
    public typealias Output = (_ annexB: Data, _ pts90k: UInt64, _ keyframe: Bool) -> Void

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var forceKeyframe = true
    private let output: Output
    public private(set) var lowLatencyMode = false

    /// `compatible`: Main profile without the low-latency encoder, which older TVs decode
    /// more reliably than the default Constrained High profile.
    public init(width: Int, height: Int, fps: Int, bitrate: Int, keyframeSeconds: Double,
                compatible: Bool = false, output: @escaping Output) throws {
        self.output = output
        var s: VTCompressionSession?
        let lowLatency = compatible ? nil
            : [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        var status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: lowLatency, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        lowLatencyMode = status == noErr && !compatible
        if status != noErr {
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard status == noErr, let s else {
            throw NSError(domain: "TVMirror", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't start the H.264 encoder (\(status))"])
        }
        session = s

        func set(_ key: CFString, _ value: Any) { VTSessionSetProperty(s, key: key, value: value as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_ProfileLevel,
            compatible ? kVTProfileLevel_H264_Main_AutoLevel
                : lowLatencyMode ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate)
        // Cap bursts at 1.5x the average over one second so the Wi-Fi link isn't swamped.
        set(kVTCompressionPropertyKey_DataRateLimits, [Double(bitrate) * 1.5 / 8, 1.0] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, max(1, Int(Double(fps) * keyframeSeconds)))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, keyframeSeconds)
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    deinit { invalidate() }

    public func invalidate() {
        lock.lock(); defer { lock.unlock() }
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
        session = nil
    }

    /// Ask for a keyframe on the next frame (e.g. when a new viewer joins).
    public func requestKeyframe() {
        lock.lock(); forceKeyframe = true; lock.unlock()
    }

    public func encode(_ pixelBuffer: CVPixelBuffer, pts90k: UInt64) {
        lock.lock()
        guard let s = session else { lock.unlock(); return }
        let key = forceKeyframe
        forceKeyframe = false
        lock.unlock()

        let props = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(
            s, imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: CMTimeValue(pts90k), timescale: 90_000),
            duration: .invalid, frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.emit(sample)
        }
    }

    private func emit(_ sample: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sample), let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)

        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data(startCode + [0x09, 0xF0])          // access unit delimiter
        if keyframe, let fmt = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let ptr { out.append(contentsOf: startCode); out.append(ptr, count: size) }
            }
        }

        // AVCC (4-byte big-endian lengths) -> Annex B (start codes)
        let length = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: length)
        avcc.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        var i = 0
        while i + 4 <= avcc.count {
            let n = Int(avcc[i]) << 24 | Int(avcc[i + 1]) << 16 | Int(avcc[i + 2]) << 8 | Int(avcc[i + 3])
            i += 4
            guard n > 0, i + n <= avcc.count else { break }
            out.append(contentsOf: startCode)
            out.append(avcc[i..<(i + n)])
            i += n
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let pts90k = UInt64(max(0, CMTimeConvertScale(pts, timescale: 90_000, method: .default).value))
        output(out, pts90k, keyframe)
    }
}
