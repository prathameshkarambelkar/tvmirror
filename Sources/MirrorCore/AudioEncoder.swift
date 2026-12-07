import Foundation
import AudioToolbox

/// AAC-LC encoder (AudioToolbox): 1024 interleaved stereo float frames in,
/// one ADTS-framed AAC packet out.
public final class AACEncoder {
    public static let sampleRate = 48_000
    public static let framesPerPacket = 1024

    private var converter: AudioConverterRef?
    private let input = UnsafeMutablePointer<Float>.allocate(capacity: framesPerPacket * 2)
    private var inputPending = false
    private var outBuffer = [UInt8](repeating: 0, count: 4096)

    public init(bitrate: Int = 192_000) throws {
        var inFmt = AudioStreamBasicDescription(
            mSampleRate: Double(Self.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
            mBitsPerChannel: 32, mReserved: 0)
        var outFmt = AudioStreamBasicDescription(
            mSampleRate: Double(Self.sampleRate), mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        let st = AudioConverterNew(&inFmt, &outFmt, &converter)
        guard st == noErr, let converter else {
            throw NSError(domain: "TVMirror", code: Int(st),
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't start the AAC encoder (\(st))"])
        }
        var br = UInt32(bitrate)
        AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &br)
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
        input.deallocate()
    }

    /// `samples` must hold exactly 1024 stereo frames (2048 floats).
    /// Returns nil while the encoder is still priming.
    public func encode(_ samples: UnsafePointer<Float>) -> Data? {
        guard let converter else { return nil }
        input.update(from: samples, count: Self.framesPerPacket * 2)
        inputPending = true

        var packets: UInt32 = 1
        var desc = AudioStreamPacketDescription()
        let status: OSStatus = outBuffer.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            return AudioConverterFillComplexBuffer(
                converter, { _, ioPackets, ioData, _, user in
                    let me = Unmanaged<AACEncoder>.fromOpaque(user!).takeUnretainedValue()
                    guard me.inputPending else { ioPackets.pointee = 0; return 1 }   // "no more input for now"
                    me.inputPending = false
                    ioPackets.pointee = UInt32(AACEncoder.framesPerPacket)
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mNumberChannels = 2
                    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(me.input)
                    ioData.pointee.mBuffers.mDataByteSize = UInt32(AACEncoder.framesPerPacket * 8)
                    return noErr
                }, Unmanaged.passUnretained(self).toOpaque(), &packets, &abl, &desc)
        }
        guard status == noErr || status == 1, packets > 0 else { return nil }
        let size = Int(desc.mDataByteSize)
        guard size > 0 else { return nil }
        return Self.adtsHeader(payload: size) + Data(outBuffer[0..<size])
    }

    static func adtsHeader(payload: Int) -> Data {
        let len = payload + 7
        let profile = 1          // AAC LC (object type 2) - 1
        let freqIndex = 3        // 48 kHz
        let channels = 2
        return Data([
            0xFF, 0xF1,
            UInt8((profile << 6) | (freqIndex << 2) | (channels >> 2)),
            UInt8(((channels & 3) << 6) | (len >> 11)),
            UInt8((len >> 3) & 0xFF),
            UInt8(((len & 7) << 5) | 0x1F),
            0xFC,
        ])
    }
}
