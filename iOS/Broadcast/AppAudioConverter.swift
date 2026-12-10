import Foundation
import AudioToolbox
import CoreMedia
import MirrorCore

/// Converts ReplayKit's app audio (often 44.1 kHz, mono or stereo, 16-bit, sometimes
/// big-endian) into the 48 kHz stereo float the AAC encoder takes, and queues it.
final class AppAudioConverter {
    private let ring: AudioRing
    private var converter: AudioConverterRef?
    private var inFormat = AudioStreamBasicDescription()
    private var output = [Float](repeating: 0, count: 48_000 * 2)

    init(ring: AudioRing) { self.ring = ring }

    deinit { if let converter { AudioConverterDispose(converter) } }

    private static let outFormat = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
        mBitsPerChannel: 32, mReserved: 0)

    private final class Input {
        var list: UnsafeMutableAudioBufferListPointer
        var frames: UInt32
        init(_ l: UnsafeMutableAudioBufferListPointer, _ f: UInt32) { list = l; frames = f }
    }

    func push(_ sample: CMSampleBuffer) {
        guard let fd = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate > 0 else { return }
        if converter == nil || !Self.same(asbd, inFormat) {
            if let converter { AudioConverterDispose(converter) }
            converter = nil
            var i = asbd, o = Self.outFormat
            guard AudioConverterNew(&i, &o, &converter) == noErr else { return }
            inFormat = asbd
            if asbd.mChannelsPerFrame == 1, let converter {
                // Mono in: send it to both speakers.
                var map: [Int32] = [0, 0]
                AudioConverterSetProperty(converter, kAudioConverterChannelMap,
                                          UInt32(MemoryLayout<Int32>.size * 2), &map)
            }
        }
        guard let converter else { return }

        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0 else { return }
        var block: CMBlockBuffer?
        var needed = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: 16)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: needed,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block) == noErr
        else { return }

        let input = Input(UnsafeMutableAudioBufferListPointer(abl), UInt32(frames))
        let capacity = min(output.count / 2, Int(Double(frames) * 48_000 / asbd.mSampleRate) + 64)
        var produced = UInt32(capacity)
        output.withUnsafeMutableBufferPointer { out in
            var outList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(capacity * 8),
                                      mData: UnsafeMutableRawPointer(out.baseAddress)))
            let status = AudioConverterFillComplexBuffer(converter, { _, ioPackets, ioData, _, user in
                let input = Unmanaged<Input>.fromOpaque(user!).takeUnretainedValue()
                guard input.frames > 0 else { ioPackets.pointee = 0; return 1 }   // no more for now
                ioPackets.pointee = input.frames
                input.frames = 0
                let dst = UnsafeMutableAudioBufferListPointer(ioData)
                for i in 0..<min(dst.count, input.list.count) { dst[i] = input.list[i] }
                return noErr
            }, Unmanaged.passUnretained(input).toOpaque(), &produced, &outList, nil)
            guard status == noErr || status == 1, produced > 0 else { return }
            ring.append(out.baseAddress!, frames: Int(produced))
        }
    }

    private static func same(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate && a.mFormatFlags == b.mFormatFlags && a.mChannelsPerFrame == b.mChannelsPerFrame
            && a.mBitsPerChannel == b.mBitsPerChannel && a.mBytesPerFrame == b.mBytesPerFrame
    }
}
