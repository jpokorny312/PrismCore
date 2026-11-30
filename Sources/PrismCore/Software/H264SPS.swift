import Foundation

/// What the first **sequence parameter set** (SPS) of an H.264 stream says about how its
/// pictures are coded and how big they are: the two facts the decoder's route depends on
/// (is it fields, is it the hardware's kind of stream) and the size the first picture will
/// measure, all read **before any picture exists**.
///
/// Every field is optional because an SPS can be read up to a point and no further: the
/// value is `nil` when the bits that carry it could not be read (a truncated or corrupt
/// SPS, a profile this parser does not know) and never a guess. `nil` for
/// `frameMbsOnly` is "not understood" - a caller that decides on this keeps its old
/// behaviour for it.
struct H264SPSFacts: Equatable, Sendable {

    /// `frame_mbs_only_flag`: every coded picture is a frame made of macroblocks. `false`
    /// is **interlaced coding**: pictures may be coded as fields, or with macroblock-
    /// adaptive frame/field coding (`mbaff`) - the coding tools of interlaced broadcast,
    /// whatever the container says about the fields. Apple's hardware decoder refuses such
    /// a stream.
    var frameMbsOnly: Bool?

    /// `mb_adaptive_frame_field_flag`. Only coded when `frameMbsOnly` is `false`; `false`
    /// for a stream that is `frameMbsOnly`, `nil` when it could not be read.
    var mbaff: Bool?

    /// The picture size the SPS states, **after its cropping rectangle**: what the first
    /// decoded picture will measure (`AVFrame.width` and `.height`). `nil` when the SPS
    /// could not be read that far, when the cropping leaves no picture, and when the size
    /// is not one a picture can have (more than 16384 in a direction).
    var width: Int?
    var height: Int?

    /// An SPS that could not be read as far as `frame_mbs_only_flag`.
    static let unreadable = H264SPSFacts(frameMbsOnly: nil, mbaff: nil, width: nil, height: nil)

    /// Whether the SPS says the pictures are coded as fields or macroblock pairs
    /// (`frame_mbs_only_flag` 0); `nil` when that is not known.
    var interlacedCoding: Bool? { frameMbsOnly.map { !$0 } }
}

/// A reader for the head of an H.264 SPS - as far as `frame_cropping` - written for one
/// purpose: the join and the route read it from bytes a **live stream** hands over, which
/// may be cut, corrupt or not an SPS at all. So it never indexes without a bound, never
/// loops without one (every count that sizes a loop is capped before the loop), never
/// allocates by what the bytes claim, and answers `nil` for what it could not read.
///
/// It does not validate the SPS (that is the decoder's job and it does it); the plausibility
/// checks here (a known profile, an id and a few counts inside the ranges the standard
/// allows, a size a picture can have) exist so that bytes that are *not* an SPS are not
/// read as one: a wrong "interlaced" would take the hardware away from a progressive stream.
enum H264SPS {

    /// Profiles whose SPS carries the chroma format, bit depth and scaling lists
    /// (H.264 7.3.2.1.1).
    private static let highProfiles: Set<UInt32> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
    /// The profiles without those: Baseline, Main and Extended.
    private static let simpleProfiles: Set<UInt32> = [66, 77, 88]

    /// The largest width or height, in luma samples, a size is reported for.
    static let maxPlausibleDimension = 16_384

    /// The RBSP of a NAL unit: its payload with the emulation prevention bytes taken out
    /// (every `00 00 03` of a NAL unit is `00 00` plus a byte that exists only to keep a
    /// start code from appearing inside it).
    static func unescape<Bytes: Sequence>(_ bytes: Bytes) -> [UInt8] where Bytes.Element == UInt8 {
        var rbsp: [UInt8] = []
        var zeros = 0
        for byte in bytes {
            if zeros >= 2, byte == 3 {
                zeros = 0
                continue
            }
            rbsp.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return rbsp
    }

    /// Reads the SPS whose RBSP this is (the NAL header byte is not part of it).
    static func parse(rbsp: [UInt8]) -> H264SPSFacts {
        var reader = BitReader(bytes: rbsp)

        guard let profile = reader.bits(8), simpleProfiles.contains(profile) || highProfiles.contains(profile),
              reader.skip(16),   // the constraint flags and reserved bits, then level_idc
              let spsID = reader.ue(), spsID <= 31 else { return .unreadable }

        // Without the high profiles' extra syntax the stream is 4:2:0, 8 bit.
        var chromaFormat: UInt32 = 1
        var separateColourPlane = false
        if highProfiles.contains(profile) {
            guard let format = reader.ue(), format <= 3 else { return .unreadable }
            chromaFormat = format
            if format == 3 {
                guard let separate = reader.bit() else { return .unreadable }
                separateColourPlane = separate == 1
            }
            guard let lumaDepth = reader.ue(), lumaDepth <= 6,
                  let chromaDepth = reader.ue(), chromaDepth <= 6,
                  reader.skip(1),   // qpprime_y_zero_transform_bypass_flag
                  let scalingMatrixPresent = reader.bit() else { return .unreadable }
            if scalingMatrixPresent == 1 {
                // Eight lists (twelve for 4:4:4): six of 4x4 and the rest of 8x8 entries.
                for index in 0..<(format != 3 ? 8 : 12) {
                    guard let present = reader.bit() else { return .unreadable }
                    if present == 1, !reader.skipScalingList(size: index < 6 ? 16 : 64) { return .unreadable }
                }
            }
        }

        guard let log2MaxFrameNumMinus4 = reader.ue(), log2MaxFrameNumMinus4 <= 12,
              let pictureOrderCountType = reader.ue(), pictureOrderCountType <= 2 else { return .unreadable }
        if pictureOrderCountType == 0 {
            guard let log2MaxPocLsbMinus4 = reader.ue(), log2MaxPocLsbMinus4 <= 12 else { return .unreadable }
        } else if pictureOrderCountType == 1 {
            guard reader.skip(1),   // delta_pic_order_always_zero_flag
                  reader.se() != nil, reader.se() != nil,
                  let referenceFramesInCycle = reader.ue(), referenceFramesInCycle <= 255 else { return .unreadable }
            for _ in 0..<referenceFramesInCycle {
                guard reader.se() != nil else { return .unreadable }   // offset_for_ref_frame
            }
        }

        guard let maxReferenceFrames = reader.ue(), maxReferenceFrames <= 16,
              reader.skip(1),   // gaps_in_frame_num_value_allowed_flag
              let widthInMacroblocksMinus1 = reader.ue(), widthInMacroblocksMinus1 < 1024,
              let heightInMapUnitsMinus1 = reader.ue(), heightInMapUnitsMinus1 < 1024,
              let frameMbsOnlyBit = reader.bit() else { return .unreadable }

        // Everything above is plausible: from here on what is read is a fact, and what is
        // not read stays `nil`.
        let frameMbsOnly = frameMbsOnlyBit == 1
        var facts = H264SPSFacts(frameMbsOnly: frameMbsOnly, mbaff: frameMbsOnly ? false : nil, width: nil, height: nil)
        if !frameMbsOnly {
            guard let mbaff = reader.bit() else { return facts }
            facts.mbaff = mbaff == 1
        }

        guard reader.skip(1),   // direct_8x8_inference_flag
              let croppingBit = reader.bit() else { return facts }
        var crop = (left: 0, right: 0, top: 0, bottom: 0)
        if croppingBit == 1 {
            guard let left = reader.ue(), let right = reader.ue(), let top = reader.ue(), let bottom = reader.ue() else {
                return facts
            }
            crop = (Int(left), Int(right), Int(top), Int(bottom))
        }

        // The size in luma samples: a frame is `PicHeightInMapUnits` rows of macroblocks, twice
        // that for a stream that codes fields (a map unit is then a pair).
        let rowsPerMapUnit = frameMbsOnly ? 1 : 2
        var width = (Int(widthInMacroblocksMinus1) + 1) * 16
        var height = (Int(heightInMapUnitsMinus1) + 1) * rowsPerMapUnit * 16
        // The crop offsets count in units of the chroma subsampling (and two lines more for a
        // stream that codes fields); a monochrome stream and one with separate colour planes
        // count in single samples (H.264 7.4.2.1.1).
        let chromaArrayType = separateColourPlane ? 0 : Int(chromaFormat)
        let unitX = chromaArrayType == 1 || chromaArrayType == 2 ? 2 : 1
        let unitY = (chromaArrayType == 1 ? 2 : 1) * rowsPerMapUnit
        width -= unitX * (crop.left + crop.right)
        height -= unitY * (crop.top + crop.bottom)
        if width > 0, height > 0, width <= maxPlausibleDimension, height <= maxPlausibleDimension {
            facts.width = width
            facts.height = height
        }
        return facts
    }

    /// Reads bits most significant first from a byte array, and never past its end: every
    /// read answers `nil` (and every skip `false`) once the bytes have run out.
    private struct BitReader {
        let bytes: [UInt8]
        /// In bits from the start.
        var position = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var remaining: Int { bytes.count * 8 - position }

        mutating func bit() -> UInt32? {
            guard remaining >= 1 else { return nil }
            let value = (bytes[position >> 3] >> UInt8(7 - (position & 7))) & 1
            position += 1
            return UInt32(value)
        }

        /// `count` bits (at most 32) as an unsigned number.
        mutating func bits(_ count: Int) -> UInt32? {
            guard count >= 0, count <= 32, remaining >= count else { return nil }
            var value: UInt64 = 0
            for _ in 0..<count {
                value = (value << 1) | UInt64(bit() ?? 0)
            }
            return UInt32(truncatingIfNeeded: value)
        }

        mutating func skip(_ count: Int) -> Bool {
            guard count >= 0, remaining >= count else { return false }
            position += count
            return true
        }

        /// An unsigned Exp-Golomb code, `ue(v)`: up to 31 leading zeros, so the value fits 32 bits.
        mutating func ue() -> UInt32? {
            var zeros = 0
            while true {
                guard let next = bit() else { return nil }
                if next == 1 { break }
                zeros += 1
                if zeros > 31 { return nil }
            }
            guard zeros > 0 else { return 0 }
            guard let suffix = bits(zeros) else { return nil }
            return (UInt32(1) << UInt32(zeros)) - 1 + suffix
        }

        /// A signed Exp-Golomb code, `se(v)`.
        mutating func se() -> Int64? {
            guard let code = ue() else { return nil }
            let magnitude = Int64((UInt64(code) + 1) / 2)
            return code & 1 == 1 ? magnitude : -magnitude
        }

        /// A `scaling_list`: `size` entries, each a delta that ends the list early when it brings
        /// the running value to zero (H.264 7.3.2.1.1.1). Only read past, never used.
        mutating func skipScalingList(size: Int) -> Bool {
            var last: Int64 = 8
            var next: Int64 = 8
            for _ in 0..<size {
                if next != 0 {
                    guard let delta = se() else { return false }
                    next = (last + delta + 256) % 256
                    if next < 0 { next += 256 }
                }
                last = next == 0 ? last : next
            }
            return true
        }
    }
}

extension AnnexBScan {

    /// The first SPS of an Annex B byte stream (an access unit, or extradata in that form), read:
    /// the first NAL unit of type 7 is unescaped and parsed. `unreadable` when the bytes are not
    /// Annex B, hold no SPS, or hold one that cannot be read.
    static func firstSPS(in bytes: UnsafeBufferPointer<UInt8>) -> H264SPSFacts {
        guard let payload = payloadOfFirstNAL(ofH264Type: 7, in: bytes) else { return .unreadable }
        return H264SPS.parse(rbsp: H264SPS.unescape(payload))
    }

    /// The first SPS in a codec context's extradata, in either of the two forms it has: the
    /// `avcC` record of an MP4 or Matroska file (version byte 1, then the SPSs with a 16-bit
    /// length each) or Annex B (what a transport stream's probe extracts from the stream).
    static func firstSPS(inExtradata bytes: UnsafeBufferPointer<UInt8>) -> H264SPSFacts {
        guard let first = bytes.first else { return .unreadable }
        guard first == 1 else { return firstSPS(in: bytes) }   // not avcC: a start code opens an Annex B one
        // configurationVersion, profile, compatibility, level, lengthSizeMinusOne, then the number of SPSs.
        guard bytes.count >= 8, bytes[5] & 0x1F >= 1 else { return .unreadable }
        let length = Int(bytes[6]) << 8 | Int(bytes[7])
        let start = 8
        // The NAL header byte and at least one byte of payload, all inside the record.
        guard length >= 2, start + length <= bytes.count, bytes[start] & 0x80 == 0, bytes[start] & 0x1F == 7 else {
            return .unreadable
        }
        return H264SPS.parse(rbsp: H264SPS.unescape(bytes[(start + 1)..<(start + length)]))
    }

    /// The payload (after the one-byte NAL header, up to the next start code, trailing zero bytes
    /// trimmed) of the first NAL unit of the given H.264 type, or `nil` when there is none or the
    /// bytes are not Annex B.
    private static func payloadOfFirstNAL(
        ofH264Type wanted: UInt8, in bytes: UnsafeBufferPointer<UInt8>
    ) -> Slice<UnsafeBufferPointer<UInt8>>? {
        let count = bytes.count
        guard count >= 4, startCodeOpens(in: bytes, within: startCodeSearchWindow) else { return nil }

        func payload(from start: Int, to end: Int) -> Slice<UnsafeBufferPointer<UInt8>>? {
            var last = end
            while last > start, bytes[last - 1] == 0 { last -= 1 }
            return last > start ? bytes[start..<last] : nil
        }

        var payloadStart: Int?
        var index = 0
        while index + 2 < count {
            if bytes[index + 2] > 1 {
                index += 3
                continue
            }
            guard bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 else {
                index += 1
                continue
            }
            // A start code: it ends the NAL unit being collected, if there is one.
            if let payloadStart { return payload(from: payloadStart, to: index) }
            let header = index + 3
            index = header
            guard header < count, bytes[header] & 0x80 == 0 else { continue }
            if bytes[header] & 0x1F == wanted { payloadStart = header + 1 }
        }
        if let payloadStart { return payload(from: payloadStart, to: count) }
        return nil
    }
}
