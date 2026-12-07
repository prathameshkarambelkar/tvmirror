import Foundation

/// A small MPEG-TS muxer for one H.264 video stream and one AAC (ADTS) audio
/// stream: PAT/PMT, PES packetisation, PCR on the video PID.
/// Not thread-safe: call it from one serial queue.
public final class TSMuxer {
    public static let packetSize = 188
    static let pmtPID: UInt16 = 0x1000
    static let videoPID: UInt16 = 0x100
    static let audioPID: UInt16 = 0x101

    /// A ready-made null packet (PID 0x1FFF), used for padding.
    public static let nullPacket: Data = {
        var p = [UInt8](repeating: 0xFF, count: packetSize)
        p[0] = 0x47; p[1] = 0x1F; p[2] = 0xFF; p[3] = 0x10
        return Data(p)
    }()

    /// What the "end of the file" looks like: tables plus a tiny video access
    /// unit with PCR and PTS four hours in. A player hunting for the stream's
    /// duration finds it on its first read instead of scanning backwards
    /// through megabytes of data (which delays the start by ~10 s).
    public static let endOfFile: Data = {
        let m = TSMuxer(ptsDelayMs: 0)
        let aud = Data([0, 0, 0, 1, 0x09, 0xF0])
        return m.video(aud, pts: 4 * 3600 * 90_000, keyframe: true)
    }()

    private var continuity: [UInt16: UInt8] = [:]
    private var lastTablesAt: UInt64?
    /// How far presentation runs ahead of the clock (PCR), in 90 kHz ticks.
    private let ptsDelay: UInt64

    public init(ptsDelayMs: Int = 100) {
        ptsDelay = UInt64(ptsDelayMs) * 90
    }

    /// `pts` is in 90 kHz ticks from the start of the session.
    /// Returns TS packets; keyframes start with PAT/PMT so a new viewer can join there.
    public func video(_ annexB: Data, pts: UInt64, keyframe: Bool) -> Data {
        var out = Data()
        if keyframe || lastTablesAt.map({ pts &- $0 > 45_000 }) ?? true {
            out.append(tables())
            lastTablesAt = pts
        }
        var pes = pesHeader(streamID: 0xE0, payloadLength: nil, pts: pts + ptsDelay)
        pes.append(annexB)
        out.append(packetize(pid: Self.videoPID, payload: pes, pcr: pts, randomAccess: keyframe))
        return out
    }

    public func audio(_ adts: Data, pts: UInt64) -> Data {
        var pes = pesHeader(streamID: 0xC0, payloadLength: adts.count, pts: pts + ptsDelay)
        pes.append(adts)
        return packetize(pid: Self.audioPID, payload: pes, pcr: nil, randomAccess: false)
    }

    // MARK: - Tables

    private func tables() -> Data {
        let pat: [UInt8] = [0x00, 0xB0, 13, 0x00, 0x01, 0xC1, 0x00, 0x00,
                            0x00, 0x01, 0xE0 | UInt8(Self.pmtPID >> 8), UInt8(Self.pmtPID & 0xFF)]
        let v = Self.videoPID, a = Self.audioPID
        let pmt: [UInt8] = [0x02, 0xB0, 23, 0x00, 0x01, 0xC1, 0x00, 0x00,
                            0xE0 | UInt8(v >> 8), UInt8(v & 0xFF), 0xF0, 0x00,
                            0x1B, 0xE0 | UInt8(v >> 8), UInt8(v & 0xFF), 0xF0, 0x00,   // H.264
                            0x0F, 0xE0 | UInt8(a >> 8), UInt8(a & 0xFF), 0xF0, 0x00]   // AAC ADTS
        return psiPacket(pid: 0, section: pat) + psiPacket(pid: Self.pmtPID, section: pmt)
    }

    private func psiPacket(pid: UInt16, section: [UInt8]) -> Data {
        var body = section
        let crc = CRC32MPEG.checksum(body)
        body += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
        var p = [UInt8](repeating: 0xFF, count: Self.packetSize)
        p[0] = 0x47
        p[1] = 0x40 | UInt8(pid >> 8)
        p[2] = UInt8(pid & 0xFF)
        p[3] = 0x10 | nextCC(pid)
        p[4] = 0x00 // pointer field
        p.replaceSubrange(5..<(5 + body.count), with: body)
        return Data(p)
    }

    // MARK: - PES

    private func pesHeader(streamID: UInt8, payloadLength: Int?, pts: UInt64) -> Data {
        var h: [UInt8] = [0x00, 0x00, 0x01, streamID]
        let len = payloadLength.map { $0 + 8 } ?? 0          // 3 header bytes + 5 PTS bytes
        let field = len > 0xFFFF ? 0 : len
        h += [UInt8(field >> 8), UInt8(field & 0xFF), 0x80, 0x80, 0x05]
        h += [0x21 | UInt8((pts >> 29) & 0x0E),
              UInt8((pts >> 22) & 0xFF),
              UInt8((pts >> 14) & 0xFE) | 1,
              UInt8((pts >> 7) & 0xFF),
              UInt8((pts << 1) & 0xFE) | 1]
        return Data(h)
    }

    private func packetize(pid: UInt16, payload: Data, pcr: UInt64?, randomAccess: Bool) -> Data {
        var out = Data(capacity: (payload.count / 184 + 1) * Self.packetSize)
        payload.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            var offset = 0
            var first = true
            while offset < src.count {
                var af: [UInt8] = []                  // adaptation field body (after its length byte)
                var hasAF = false
                if first && (pcr != nil || randomAccess) {
                    hasAF = true
                    af.append((randomAccess ? 0x40 : 0) | (pcr != nil ? 0x10 : 0))
                    if let base = pcr {
                        af += [UInt8((base >> 25) & 0xFF), UInt8((base >> 17) & 0xFF),
                               UInt8((base >> 9) & 0xFF), UInt8((base >> 1) & 0xFF),
                               UInt8((base & 1) << 7) | 0x7E, 0x00]
                    }
                }
                var afTotal = hasAF ? 1 + af.count : 0
                let remaining = src.count - offset
                let space = 184 - afTotal
                if remaining < space {                // last packet: pad with stuffing
                    let stuffing = space - remaining
                    if !hasAF {
                        hasAF = true
                        if stuffing > 1 { af = [0x00] + [UInt8](repeating: 0xFF, count: stuffing - 2) }
                        afTotal = stuffing
                    } else {
                        af += [UInt8](repeating: 0xFF, count: stuffing)
                        afTotal += stuffing
                    }
                }
                let take = min(remaining, 184 - afTotal)

                var p = [UInt8](repeating: 0xFF, count: Self.packetSize)
                p[0] = 0x47
                p[1] = (first ? 0x40 : 0) | UInt8((pid >> 8) & 0x1F)
                p[2] = UInt8(pid & 0xFF)
                p[3] = (hasAF ? 0x30 : 0x10) | nextCC(pid)
                var i = 4
                if hasAF {
                    p[i] = UInt8(afTotal - 1); i += 1
                    for b in af { p[i] = b; i += 1 }
                }
                p.withUnsafeMutableBytes { dst in
                    dst.baseAddress!.advanced(by: i)
                        .copyMemory(from: src.baseAddress!.advanced(by: offset), byteCount: take)
                }
                out.append(contentsOf: p)
                offset += take
                first = false
            }
        }
        return out
    }

    private func nextCC(_ pid: UInt16) -> UInt8 {
        let c = continuity[pid, default: 0]
        continuity[pid] = (c + 1) & 0x0F
        return c
    }
}

enum CRC32MPEG {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i) << 24
        for _ in 0..<8 { c = (c & 0x8000_0000) != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
        return c
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes { crc = (crc << 8) ^ table[Int(((crc >> 24) ^ UInt32(b)) & 0xFF)] }
        return crc
    }
}
