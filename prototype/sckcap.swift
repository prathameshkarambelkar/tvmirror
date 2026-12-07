// sckcap — capture the main display (and the Mac's sound) with ScreenCaptureKit.
// Video: raw NV12 frames on stdout at a steady FPS (the last frame repeats when
// the screen is static, so the TV never starves).
// Audio: 48 kHz stereo float32 interleaved, written to AUDIO_PATH, paced by the
// same clock as the video so the two stay in sync.
// Usage: sckcap WIDTH HEIGHT FPS [--crop16x9] [--audio AUDIO_PATH]
//        sckcap --check
import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import AudioToolbox

let args = CommandLine.arguments
let check = args.count > 1 && args[1] == "--check"
let W = check ? 320 : Int(args[1])!
let H = check ? 180 : Int(args[2])!
let FPS = check ? 30 : Int(args[3])!
let crop = args.contains("--crop16x9")
let audioPath: String? = args.firstIndex(of: "--audio").map { args[$0 + 1] }
let RATE = 48000
let samplesPerTick = RATE / FPS            // stereo frames per video frame

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

final class Grabber: NSObject, SCStreamOutput, SCStreamDelegate {
    let lock = NSLock()
    var latest: Data?
    var audio = [Float]()                  // interleaved L R L R …
    var audioSeen = 0

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { onAudio(sb); return }
        guard type == .screen, let pb = sb.imageBuffer else { return }
        if let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
           let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        var d = Data(capacity: W * H * 3 / 2)
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let rows = plane == 0 ? H : H / 2
            for r in 0..<rows { d.append(base + r * bpr, count: W) }
        }
        lock.lock(); latest = d; lock.unlock()
        if check { log("ok"); exit(0) }
    }

    func onAudio(_ sb: CMSampleBuffer) {
        let bufs = AudioBufferList.allocate(maximumBuffers: 2)   // room for 2 planar channels
        defer { free(bufs.unsafeMutablePointer) }
        var block: CMBlockBuffer?
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: nil, bufferListOut: bufs.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: 2),
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &block)
        guard st == noErr else { return }
        let n = CMSampleBufferGetNumSamples(sb)
        var out = [Float](repeating: 0, count: n * 2)
        if bufs.count >= 2 {               // planar: one buffer per channel
            let l = bufs[0].mData!.assumingMemoryBound(to: Float.self)
            let r = bufs[1].mData!.assumingMemoryBound(to: Float.self)
            for i in 0..<n { out[2*i] = l[i]; out[2*i+1] = r[i] }
        } else if bufs.count == 1 {        // already interleaved
            let p = bufs[0].mData!.assumingMemoryBound(to: Float.self)
            let ch = Int(bufs[0].mNumberChannels)
            for i in 0..<n { out[2*i] = p[i*ch]; out[2*i+1] = p[i*ch + (ch > 1 ? 1 : 0)] }
        }
        lock.lock()
        audio.append(contentsOf: out)
        let maxKeep = RATE * 2 / 5 * 2     // cap backlog at 0.4 s so delay can't grow
        if audio.count > maxKeep { audio.removeFirst(audio.count - maxKeep) }
        audioSeen += n
        lock.unlock()
    }

    func stream(_ s: SCStream, didStopWithError e: Error) { log("capture stopped: \(e)"); exit(2) }
}

let g = Grabber()
var keep: SCStream?

Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw NSError(domain: "no display", code: 1) }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = W; cfg.height = H
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(FPS))
        cfg.showsCursor = true
        cfg.queueDepth = 6
        if #available(macOS 14.0, *) { cfg.preservesAspectRatio = true }
        if crop {                          // centre 16:9 band of the screen (in points)
            let dw = CGFloat(display.width), dh = CGFloat(display.height)
            let ch = min(dh, dw * 9 / 16)
            cfg.sourceRect = CGRect(x: 0, y: (dh - ch) / 2, width: dw, height: ch)
        }
        if audioPath != nil {
            cfg.capturesAudio = true
            cfg.sampleRate = RATE
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = true
        }
        let s = SCStream(filter: filter, configuration: cfg, delegate: g)
        try s.addStreamOutput(g, type: .screen, sampleHandlerQueue: DispatchQueue(label: "cap"))
        if audioPath != nil {
            try s.addStreamOutput(g, type: .audio, sampleHandlerQueue: DispatchQueue(label: "aud"))
        }
        try await s.startCapture()
        keep = s
    } catch {
        log("capture failed: \(error)"); exit(1)
    }
}

if check {
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { log("no frames (permission?)"); exit(1) }
} else {
    signal(SIGPIPE, SIG_IGN)
    // Two independent writers paced by one shared clock: tick n of video and
    // tick n of audio always describe the same moment, and neither pipe can
    // block the other (ffmpeg opens/reads its inputs one at a time).
    let t0 = DispatchTime.now().uptimeNanoseconds
    let tickNs = UInt64(1_000_000_000 / FPS)
    func waitFor(tick n: UInt64) {
        let target = t0 + n * tickNs
        let now = DispatchTime.now().uptimeNanoseconds
        if target > now { usleep(useconds_t((target - now) / 1000)) }
    }
    var videoStart: UInt64? = nil          // tick of the first video frame
    Thread {
        let out = FileHandle.standardOutput
        var n: UInt64 = 0
        while true {
            waitFor(tick: n)
            g.lock.lock(); let f = g.latest; g.lock.unlock()
            if let frame = f {
                g.lock.lock(); if videoStart == nil { videoStart = n }; g.lock.unlock()
                do { try out.write(contentsOf: frame) } catch { exit(0) }
                n += 1
            } else {
                usleep(5000)                // no frame yet: don't start the clock
                n = (DispatchTime.now().uptimeNanoseconds - t0) / tickNs
            }
        }
    }.start()
    if let path = audioPath {
        Thread {
            guard let a = FileHandle(forWritingAtPath: path) else { log("can't open audio pipe"); return }
            // start audio on the same tick as the first video frame, filling
            // any startup gap with silence, so both timelines line up
            var start: UInt64? = nil
            while start == nil { g.lock.lock(); start = videoStart; g.lock.unlock(); usleep(2000) }
            var n = start!
            while true {
                waitFor(tick: n)
                var chunk = [Float](repeating: 0, count: samplesPerTick * 2)
                g.lock.lock()
                let take = min(chunk.count, g.audio.count)
                if take > 0 {
                    chunk.replaceSubrange(0..<take, with: g.audio[0..<take])
                    g.audio.removeFirst(take)
                }
                g.lock.unlock()
                do { try a.write(contentsOf: chunk.withUnsafeBufferPointer { Data(buffer: $0) }) }
                catch { exit(0) }
                n += 1
            }
        }.start()
    }
}
dispatchMain()
