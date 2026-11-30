import Foundation

/// More byte surgery on the committed transport stream, for the tests of the live
/// pump (`PumpDeferralTests`, `LiveCounterTests`): made at test time, like the cuts
/// and tears in `LiveTransportStreamFixture.swift`, so nothing new is committed as a
/// binary. Written as an extension in a file of its own because the fixture's bytes
/// are `private(set)`: each function builds a new stream from the old one's bytes.
extension TransportStreamFixture {

    /// The same pictures **timed for `rate` pictures a second** instead of the
    /// committed file's 24: every presentation and decode time of the video moves
    /// to the same multiple of `90000 / rate` ticks after the stream's first
    /// timestamp, in the same order, and nothing else changes - the sound keeps its
    /// times, the pictures keep their bytes.
    ///
    /// It makes a stream whose pictures are as close together as a 1080i50 channel's
    /// are, so that "the sound is 1.2 s behind the picture" is 60 pictures and not
    /// 29; what a picture weighs is the test's business (the caps are set in this
    /// stream's own pictures, not in megabytes).
    func withPictureRate(_ rate: Int) throws -> TransportStreamFixture {
        guard rate > 0 else { throw Failure(description: "a picture rate of \(rate)") }
        let sourceTicks = 90_000.0 / 24.0
        let factor = (90_000.0 / Double(rate)) / sourceTicks
        var out = bytes
        var origin: UInt64?
        for start in pesStarts(pid: Self.videoPID) {
            let base = start.packet * Self.packetSize
            var offset = base + 4
            if (out[base + 3] >> 4) & 0b10 != 0 { offset += 1 + Int(out[base + 4]) }
            guard out[offset] == 0, out[offset + 1] == 0, out[offset + 2] == 1, out[offset + 7] & 0x80 != 0 else {
                throw Failure(description: "video PES in TS packet \(start.packet) has no PTS")
            }
            let hasDTS = out[offset + 7] & 0x40 != 0
            let pts = Self.readTimestamp(out, at: offset + 9)
            let dts = hasDTS ? Self.readTimestamp(out, at: offset + 14) : pts
            // The first decode time of the stream is the origin: nothing is earlier.
            let zero = origin ?? min(pts, dts)
            origin = zero
            func moved(_ ticks: UInt64) -> UInt64 {
                zero + UInt64((Double(max(ticks, zero) - zero) * factor).rounded())
            }
            Self.writeTimestamp(moved(pts), to: &out, at: offset + 9)
            if hasDTS { Self.writeTimestamp(moved(dts), to: &out, at: offset + 14) }
        }
        return try TransportStreamFixture(bytes: out)
    }

    /// The stream with **one transport packet's continuity counter wrong**: the
    /// `number`-th packet (counted from 0) of `pid` carries a counter five steps off,
    /// which is what a lost packet looks like to the demuxer. It flags the packets it
    /// was making at the time `AV_PKT_FLAG_CORRUPT` (and says so at debug level).
    func withBrokenContinuity(ofPacket number: Int, pid: Int) throws -> TransportStreamFixture {
        var out = bytes
        var seen = 0
        for base in stride(from: 0, to: out.count, by: Self.packetSize) {
            guard (Int(out[base + 1] & 0x1F) << 8) | Int(out[base + 2]) == pid else { continue }
            if seen == number {
                let counter = (out[base + 3] & 0x0F &+ 5) & 0x0F
                out[base + 3] = (out[base + 3] & 0xF0) | counter
                return try TransportStreamFixture(bytes: out)
            }
            seen += 1
        }
        throw Failure(description: "no packet number \(number) of PID \(pid)")
    }

    // MARK: - PES timestamps

    /// The 33-bit time of the five bytes at `position` (a PTS or a DTS field).
    private static func readTimestamp(_ bytes: [UInt8], at position: Int) -> UInt64 {
        let b = bytes[position..<(position + 5)].map(UInt64.init)
        return ((b[0] >> 1) & 0x07) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1
    }

    /// Write `ticks` into the five bytes at `position`, keeping the field's own
    /// four-bit prefix (what kind of time it is) and setting the marker bits.
    private static func writeTimestamp(_ ticks: UInt64, to bytes: inout [UInt8], at position: Int) {
        let prefix = bytes[position] & 0xF0
        bytes[position] = prefix | UInt8((ticks >> 29) & 0x0E) | 1
        bytes[position + 1] = UInt8((ticks >> 22) & 0xFF)
        bytes[position + 2] = UInt8((ticks >> 14) & 0xFE) | 1
        bytes[position + 3] = UInt8((ticks >> 7) & 0xFF)
        bytes[position + 4] = UInt8((ticks << 1) & 0xFE) | 1
    }
}
