import Testing
import Foundation
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// The reader of an H.264 SPS (`H264SPS`, `AnnexBScan.firstSPS`): what the first sequence
/// parameter set of a stream says about how its pictures are coded and how big they are.
///
/// Three kinds of evidence, none of them the reader's own belief about itself:
/// - SPSs **written by the test** (`BitWriter`) from the syntax of H.264 7.3.2.1.1, one branch of
///   the syntax at a time, so every expected value is the one the test wrote in;
/// - one SPS of a real encoder, decoded by hand from its bytes (`testARealEncodersSPS`);
/// - the SPSs of the committed fixtures, whose expected size is what **libavcodec decodes** off
///   the same bytes (`readFirstFrame`), and whose coding is checked against whether libavcodec flags
///   their pictures as interlaced.
@Suite("H.264 SPS reader")
struct H264SPSTests {

    // MARK: - An SPS written by the test

    private struct BitWriter {
        private(set) var bytes: [UInt8] = []
        private(set) var position = 0

        mutating func bit(_ value: Bool) {
            if position % 8 == 0 { bytes.append(0) }
            if value { bytes[bytes.count - 1] |= UInt8(0x80 >> (position % 8)) }
            position += 1
        }

        mutating func bits(_ value: UInt32, _ count: Int) {
            for shift in stride(from: count - 1, through: 0, by: -1) {
                bit((value >> UInt32(shift)) & 1 == 1)
            }
        }

        /// `ue(v)`: the value plus one in binary, behind as many zeros as it has bits less one.
        mutating func ue(_ value: UInt32) {
            let code = UInt64(value) + 1
            let length = 64 - code.leadingZeroBitCount
            for _ in 0..<(length - 1) { bit(false) }
            for shift in stride(from: length - 1, through: 0, by: -1) {
                bit((code >> UInt64(shift)) & 1 == 1)
            }
        }

        /// `se(v)`: 1, -1, 2, -2 ... are the codes 1, 2, 3, 4 ...
        mutating func se(_ value: Int) {
            ue(value > 0 ? UInt32(2 * value - 1) : UInt32(-2 * value))
        }

        /// The stop bit and the zeros that fill the last byte.
        mutating func trailingBits() {
            bit(true)
            while position % 8 != 0 { bit(false) }
        }
    }

    private struct Crop {
        var left: UInt32 = 0
        var right: UInt32 = 0
        var top: UInt32 = 0
        var bottom: UInt32 = 0
    }

    /// What an SPS to be written says.
    private struct Spec {
        var profile: UInt32 = 66
        var level: UInt32 = 40
        var chromaFormat: UInt32 = 1
        var separateColourPlane = false
        /// The scaling matrix of a high profile: `nil` has none; otherwise one entry per list (8, or 12
        /// for 4:4:4), `nil` for a list that is not present and else the `delta_scale` values it codes.
        var scalingLists: [[Int]?]?
        var pictureOrderCountType: UInt32 = 0
        /// The `offset_for_ref_frame` values of `pic_order_cnt_type` 1; each may be as large as 2^31 - 1.
        var referenceFrameOffsets: [Int] = [1, -2, 3]
        var frameMbsOnly = true
        var mbaff = false
        var widthInMacroblocks: UInt32 = 20
        var heightInMapUnits: UInt32 = 15
        var crop: Crop?
    }

    private struct Written {
        let rbsp: [UInt8]
        /// The position, in bits, of `frame_mbs_only_flag`.
        let frameMbsOnlyBit: Int
    }

    private static let highProfiles: Set<UInt32> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]

    private func write(_ spec: Spec) -> Written {
        var writer = BitWriter()
        writer.bits(spec.profile, 8)
        writer.bits(0, 8)            // the constraint flags and the reserved bits
        writer.bits(spec.level, 8)
        writer.ue(0)                 // seq_parameter_set_id
        if Self.highProfiles.contains(spec.profile) {
            writer.ue(spec.chromaFormat)
            if spec.chromaFormat == 3 { writer.bit(spec.separateColourPlane) }
            writer.ue(0)             // bit_depth_luma_minus8
            writer.ue(0)             // bit_depth_chroma_minus8
            writer.bit(false)        // qpprime_y_zero_transform_bypass_flag
            if let lists = spec.scalingLists {
                writer.bit(true)
                for list in lists {
                    if let deltas = list {
                        writer.bit(true)
                        for delta in deltas { writer.se(delta) }
                    } else {
                        writer.bit(false)
                    }
                }
            } else {
                writer.bit(false)
            }
        }
        writer.ue(0)                 // log2_max_frame_num_minus4
        writer.ue(spec.pictureOrderCountType)
        switch spec.pictureOrderCountType {
        case 0:
            writer.ue(2)             // log2_max_pic_order_cnt_lsb_minus4
        case 1:
            writer.bit(false)        // delta_pic_order_always_zero_flag
            writer.se(-1)            // offset_for_non_ref_pic
            writer.se(2)             // offset_for_top_to_bottom_field
            writer.ue(UInt32(spec.referenceFrameOffsets.count))   // num_ref_frames_in_pic_order_cnt_cycle
            for offset in spec.referenceFrameOffsets { writer.se(offset) }
        default:
            break
        }
        writer.ue(4)                 // max_num_ref_frames
        writer.bit(false)            // gaps_in_frame_num_value_allowed_flag
        writer.ue(spec.widthInMacroblocks - 1)
        writer.ue(spec.heightInMapUnits - 1)
        let flagBit = writer.position
        writer.bit(spec.frameMbsOnly)
        if !spec.frameMbsOnly { writer.bit(spec.mbaff) }
        writer.bit(true)             // direct_8x8_inference_flag
        if let crop = spec.crop {
            writer.bit(true)
            for offset in [crop.left, crop.right, crop.top, crop.bottom] { writer.ue(offset) }
        } else {
            writer.bit(false)
        }
        writer.bit(false)            // vui_parameters_present_flag
        writer.trailingBits()
        return Written(rbsp: writer.bytes, frameMbsOnlyBit: flagBit)
    }

    private func facts(_ spec: Spec) -> H264SPSFacts {
        H264SPS.parse(rbsp: write(spec).rbsp)
    }

    /// The NAL unit of an RBSP: the header byte and the payload with the emulation prevention bytes
    /// put in (a `03` behind every `00 00` that a byte of 3 or less follows).
    private func nal(header: UInt8 = 0x67, rbsp: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [header]
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2, byte <= 3 {
                bytes.append(3)
                zeros = 0
            }
            bytes.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return bytes
    }

    private func annexB(_ nals: [[UInt8]], startCode: [UInt8] = [0, 0, 0, 1]) -> [UInt8] {
        nals.flatMap { startCode + $0 }
    }

    private func firstSPS(in bytes: [UInt8]) -> H264SPSFacts {
        bytes.withUnsafeBufferPointer { AnnexBScan.firstSPS(in: $0) }
    }

    private func firstSPS(inExtradata bytes: [UInt8]) -> H264SPSFacts {
        bytes.withUnsafeBufferPointer { AnnexBScan.firstSPS(inExtradata: $0) }
    }

    // MARK: - The syntax, branch by branch

    @Test("A Baseline SPS says it is frame-coded, and states its size")
    func testABaselineSPS() {
        #expect(facts(Spec(widthInMacroblocks: 20, heightInMapUnits: 15))
            == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 320, height: 240))
    }

    @Test("A stream coded as fields says so, with and without macroblock-adaptive coding, and its height counts the pair of map units")
    func testAFieldCodedSPS() {
        // PAL: 45 macroblocks across, 18 map units (a pair of rows of macroblocks each) down.
        #expect(facts(Spec(frameMbsOnly: false, mbaff: false, widthInMacroblocks: 45, heightInMapUnits: 18))
            == H264SPSFacts(frameMbsOnly: false, mbaff: false, width: 720, height: 576))
        #expect(facts(Spec(frameMbsOnly: false, mbaff: true, widthInMacroblocks: 45, heightInMapUnits: 18))
            == H264SPSFacts(frameMbsOnly: false, mbaff: true, width: 720, height: 576))
    }

    @Test("The cropping rectangle is taken off the size in the units the chroma format gives it: 1088 coded lines are 1080")
    func testTheCroppingRectangle() {
        // 4:2:0, frames: an offset is two samples.
        #expect(facts(Spec(widthInMacroblocks: 120, heightInMapUnits: 68, crop: Crop(bottom: 4)))
            == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 1920, height: 1080))
        #expect(facts(Spec(widthInMacroblocks: 120, heightInMapUnits: 68, crop: Crop(left: 2, right: 2)))
            == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 1912, height: 1088))
        // 4:2:0, fields: an offset is two lines of each field, four of the frame.
        #expect(facts(Spec(frameMbsOnly: false, mbaff: true, widthInMacroblocks: 120, heightInMapUnits: 34, crop: Crop(bottom: 2)))
            == H264SPSFacts(frameMbsOnly: false, mbaff: true, width: 1920, height: 1080))
        // 4:2:2 (a profile that has the chroma format): two samples across, one line down.
        #expect(facts(Spec(profile: 122, chromaFormat: 2, widthInMacroblocks: 120, heightInMapUnits: 68, crop: Crop(right: 2, bottom: 8)))
            == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 1916, height: 1080))
        // 4:4:4 and monochrome: single samples.
        #expect(facts(Spec(profile: 244, chromaFormat: 3, widthInMacroblocks: 120, heightInMapUnits: 68, crop: Crop(left: 4, right: 4, top: 2, bottom: 2)))
            == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 1912, height: 1084))
        #expect(facts(Spec(profile: 100, chromaFormat: 0, widthInMacroblocks: 120, heightInMapUnits: 68, crop: Crop(bottom: 8)))
            == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 1920, height: 1080))
        // Separate colour planes are coded as monochrome pictures: single samples, whatever the format says.
        #expect(facts(Spec(profile: 244, chromaFormat: 3, separateColourPlane: true, widthInMacroblocks: 120, heightInMapUnits: 68, crop: Crop(bottom: 8)))
            == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 1920, height: 1080))
    }

    @Test("A cropping that leaves no picture leaves the size out and the coding in")
    func testACroppingThatLeavesNothing() {
        let spec = Spec(frameMbsOnly: false, mbaff: false, widthInMacroblocks: 45, heightInMapUnits: 18, crop: Crop(left: 200, right: 160))
        #expect(facts(spec) == H264SPSFacts(frameMbsOnly: false, mbaff: false, width: nil, height: nil))
        // Offsets that no size could have are no size either, and never a crash.
        let absurd = Spec(widthInMacroblocks: 45, heightInMapUnits: 18, crop: Crop(left: 4_000_000_000, right: 4_000_000_000))
        #expect(facts(absurd) == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: nil, height: nil))
    }

    @Test("The scaling lists of a high profile are read past, whatever they hold, to the flag behind them")
    func testTheScalingListsAreReadPast() {
        func full(_ size: Int) -> [Int] { [Int](repeating: 1, count: size) }
        // A list whose first delta brings the running value to zero is over at once (the default list).
        let early = [-8]
        let eight: [[Int]?] = [full(16), early, nil, full(16), nil, nil, full(64), early]
        let twelve: [[Int]?] = eight + [nil, full(64), early, full(64)]
        for coded in [true, false] {
            #expect(
                facts(Spec(profile: 100, scalingLists: eight, frameMbsOnly: coded, mbaff: true, widthInMacroblocks: 45, heightInMapUnits: 18))
                    == H264SPSFacts(frameMbsOnly: coded, mbaff: coded ? false : true, width: 720, height: coded ? 288 : 576)
            )
            #expect(
                facts(Spec(profile: 244, chromaFormat: 3, scalingLists: twelve, frameMbsOnly: coded, mbaff: false, widthInMacroblocks: 45, heightInMapUnits: 18))
                    == H264SPSFacts(frameMbsOnly: coded, mbaff: false, width: 720, height: coded ? 288 : 576)
            )
        }
        // No list present in a matrix that is: eight flags, all zero.
        #expect(facts(Spec(profile: 110, scalingLists: [[Int]?](repeating: nil, count: 8), frameMbsOnly: false, mbaff: true))
            .frameMbsOnly == false)
    }

    @Test("Every pictureOrderCountType is read past to the flag behind it")
    func testEveryPictureOrderCountTypeIsReadPast() {
        for type in UInt32(0)...2 {
            #expect(facts(Spec(pictureOrderCountType: type, frameMbsOnly: false, mbaff: true, widthInMacroblocks: 45, heightInMapUnits: 18))
                == H264SPSFacts(frameMbsOnly: false, mbaff: true, width: 720, height: 576), "type \(type)")
            #expect(facts(Spec(pictureOrderCountType: type, widthInMacroblocks: 45, heightInMapUnits: 18))
                == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 720, height: 288), "type \(type)")
        }
    }

    // MARK: - Emulation prevention

    @Test("Emulation prevention bytes are taken out of a payload, and only those")
    func testUnescape() {
        #expect(H264SPS.unescape([0, 0, 3, 1]) == [0, 0, 1])
        #expect(H264SPS.unescape([0, 0, 3, 0, 0, 3]) == [0, 0, 0, 0])
        #expect(H264SPS.unescape([0, 3, 1]) == [0, 3, 1], "a 3 behind a single zero is a 3")
        #expect(H264SPS.unescape([1, 0, 0, 3, 3]) == [1, 0, 0, 3], "the byte behind an emulation prevention byte is not one")
        #expect(H264SPS.unescape([]) == [])
    }

    @Test("An SPS whose bytes had to be escaped is read as the one it is")
    func testAnEscapedSPSIsReadAsTheSameSPS() throws {
        // `offset_for_ref_frame` may be as large as 2^31 - 1: a code of 31 zeros, a one and 31 zeros. Three of
        // them in a row put a run of more than sixty zero bits in the middle of the SPS, whatever byte
        // boundary it lands on, and a NAL unit may not hold `00 00` followed by a byte of 3 or less.
        let spec = Spec(
            pictureOrderCountType: 1, referenceFrameOffsets: [1 << 30, 1 << 30, 1 << 30],
            widthInMacroblocks: 45, heightInMapUnits: 18
        )
        let rbsp = write(spec).rbsp
        let escaped = nal(rbsp: rbsp)
        // The precondition: the escaping put bytes in (the NAL unit is more than its header and the RBSP).
        try #require(escaped.count > rbsp.count + 1, "the escaping put nothing in: \(escaped.count) bytes for \(rbsp.count) of RBSP")
        let expected = H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 720, height: 288)
        #expect(H264SPS.parse(rbsp: rbsp) == expected, "the SPS as written, with no escaping")
        #expect(firstSPS(in: annexB([escaped])) == expected, "the SPS behind its escaping")
        // And the extradata of a container holds the same escaped bytes: avcC with the same NAL unit.
        let avcC: [UInt8] = [1, escaped[1], escaped[2], escaped[3], 0xFF, 0xE1]
            + [UInt8(escaped.count >> 8), UInt8(escaped.count & 0xFF)] + escaped
            + [1, 0, 4, 0x68, 0xCE, 0x3C, 0x80]
        #expect(firstSPS(inExtradata: avcC) == expected, "the SPS behind its escaping, in avcC")
    }

    // MARK: - A real encoder's SPS

    @Test("An SPS of a real encoder (x264, High profile, 1080p), decoded by hand: frames, 1920x1080 after a four-offset crop at the bottom")
    func testARealEncodersSPS() {
        // The first thirteen bytes carry everything up to the cropping rectangle; the rest is the VUI,
        // which the reader never reads (and which holds an emulation prevention byte).
        let nal: [UInt8] = [
            0x67, 0x64, 0x00, 0x28, 0xAC, 0xD9, 0x40, 0x78, 0x02, 0x27, 0xE5, 0xC0, 0x44,
            0x00, 0x00, 0x03, 0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0xC8, 0x3C, 0x60, 0xC6, 0x58,
        ]
        // By hand: profile 100, level 4.0, chroma 4:2:0 at 8 bits, no scaling matrix, pic_order_cnt_type 0,
        // 4 reference frames, 119+1 macroblocks across, 67+1 map units down, frame_mbs_only 1, cropping
        // with a bottom offset of 4 (units of two lines): 1920 x (1088 - 8).
        let expected = H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 1920, height: 1080)
        #expect(firstSPS(in: annexB([nal])) == expected)
        #expect(firstSPS(in: annexB([nal], startCode: [0, 0, 1])) == expected)
    }

    // MARK: - Where an SPS is found

    @Test("The first SPS of an access unit is the one that is read, whichever start codes the units are behind and whatever is around it")
    func testTheFirstSPSOfAnAccessUnit() {
        let progressive = write(Spec(widthInMacroblocks: 20, heightInMapUnits: 15)).rbsp
        let interlaced = write(Spec(frameMbsOnly: false, mbaff: true, widthInMacroblocks: 45, heightInMapUnits: 18)).rbsp
        let aud: [UInt8] = [0x09, 0xF0]
        let pps: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x00, 0x33, 0xFF]
        let expected = H264SPSFacts(frameMbsOnly: true, mbaff: false, width: 320, height: 240)

        #expect(firstSPS(in: annexB([aud, nal(rbsp: progressive), pps, idr])) == expected)
        #expect(firstSPS(in: annexB([aud, nal(rbsp: progressive), pps, idr], startCode: [0, 0, 1])) == expected)
        // The SPS is last and nothing follows it, or zero bytes do.
        #expect(firstSPS(in: annexB([aud, pps, nal(rbsp: progressive)])) == expected)
        #expect(firstSPS(in: annexB([aud, pps, nal(rbsp: progressive)]) + [0, 0, 0]) == expected)
        // Two SPSs: the first.
        #expect(firstSPS(in: annexB([nal(rbsp: progressive), nal(rbsp: interlaced), pps, idr])) == expected)
        #expect(firstSPS(in: annexB([nal(rbsp: interlaced), nal(rbsp: progressive), pps, idr]))
            == H264SPSFacts(frameMbsOnly: false, mbaff: true, width: 720, height: 576))
        // A reference to an SPS with another nal_ref_idc is the same type.
        #expect(firstSPS(in: annexB([nal(header: 0x27, rbsp: progressive)])) == expected)
    }

    @Test("Bytes with no SPS in them, or that are not Annex B, read as nothing")
    func testNoSPSToBeFound() {
        let sps = write(Spec()).rbsp
        let pps: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x00, 0x33, 0xFF]
        #expect(firstSPS(in: annexB([pps, idr])) == .unreadable, "no SPS")
        #expect(firstSPS(in: []) == .unreadable)
        #expect(firstSPS(in: [0, 0, 0, 1]) == .unreadable, "a start code and nothing behind it")
        // The length-prefixed form of an MP4 or a Matroska file: no start code in the first sixteen bytes.
        let spsNAL = nal(rbsp: sps)
        let prefixed = [0, 0, 0, UInt8(spsNAL.count)] + spsNAL + [0, 0, 0, UInt8(pps.count)] + pps
        #expect(firstSPS(in: prefixed) == .unreadable, "length-prefixed bytes are not Annex B")
        // An SPS NAL unit whose forbidden bit is set is none.
        #expect(firstSPS(in: annexB([nal(header: 0xE7, rbsp: sps)])) == .unreadable)
        // An SPS cut off in the middle is read as far as it goes and not beyond.
        #expect(firstSPS(in: annexB([[0x67, 0x42, 0x00]])) == .unreadable)
    }

    @Test("Extradata is read in both of its forms: the avcC record of a file, and Annex B")
    func testExtradata() {
        let sps = nal(rbsp: write(Spec(frameMbsOnly: false, mbaff: true, widthInMacroblocks: 45, heightInMapUnits: 18)).rbsp)
        let pps: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]
        let expected = H264SPSFacts(frameMbsOnly: false, mbaff: true, width: 720, height: 576)

        var avcC: [UInt8] = [1, 0x4D, 0x40, 0x1E, 0xFF, 0xE1, UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)]
        avcC += sps + [1, 0, UInt8(pps.count)] + pps
        #expect(firstSPS(inExtradata: avcC) == expected)
        #expect(firstSPS(inExtradata: annexB([sps, pps])) == expected)
        #expect(firstSPS(inExtradata: annexB([sps, pps], startCode: [0, 0, 1])) == expected)

        // A record that cannot be read as one.
        #expect(firstSPS(inExtradata: []) == .unreadable)
        #expect(firstSPS(inExtradata: [1]) == .unreadable)
        var noSPS = avcC
        noSPS[5] = 0xE0
        #expect(firstSPS(inExtradata: noSPS) == .unreadable, "no SPS announced")
        #expect(firstSPS(inExtradata: Array(avcC.prefix(avcC.count - sps.count - 5))) == .unreadable, "cut inside the SPS")
        var lying = avcC
        lying[6] = 0xFF
        lying[7] = 0xFF
        #expect(firstSPS(inExtradata: lying) == .unreadable, "a length beyond the record")
        var wrongType = avcC
        wrongType[8] = 0x68
        #expect(firstSPS(inExtradata: wrongType) == .unreadable, "the first unit of the record is not an SPS")
    }

    // MARK: - Bytes that are not an SPS are not read as one

    @Test("An SPS is never guessed: every prefix that stops before the flag reads nothing, every one that reaches it reads it right")
    func testATruncatedSPSIsNeverGuessed() throws {
        let spec = Spec(
            profile: 100,
            scalingLists: [[Int]?](repeating: [Int](repeating: 1, count: 16), count: 6) + [nil, nil],
            pictureOrderCountType: 1, frameMbsOnly: false, mbaff: true,
            widthInMacroblocks: 120, heightInMapUnits: 34, crop: Crop(bottom: 2)
        )
        let written = write(spec)
        let whole = H264SPS.parse(rbsp: written.rbsp)
        try #require(whole == H264SPSFacts(frameMbsOnly: false, mbaff: true, width: 1920, height: 1080), "\(whole)")
        for length in 0...written.rbsp.count {
            let cut = H264SPS.parse(rbsp: Array(written.rbsp.prefix(length)))
            if length * 8 <= written.frameMbsOnlyBit {
                #expect(cut == .unreadable, "\(length) bytes end before the flag but read \(cut)")
            } else {
                #expect(cut.frameMbsOnly == false, "\(length) bytes hold the flag but read \(cut)")
            }
            // What is not known is not made up: a size is the whole SPS's or nothing.
            #expect(cut.width == nil || cut.width == 1920, "\(length) bytes: \(cut)")
            #expect(cut.height == nil || cut.height == 1080, "\(length) bytes: \(cut)")
        }
    }

    @Test("Bytes that are not an SPS read as nothing")
    func testGarbageIsNotAnSPS() {
        let good = write(Spec()).rbsp
        var badProfile = good
        badProfile[0] = 0          // no profile 0
        #expect(H264SPS.parse(rbsp: badProfile) == .unreadable)
        badProfile[0] = 255
        #expect(H264SPS.parse(rbsp: badProfile) == .unreadable)
        #expect(H264SPS.parse(rbsp: []) == .unreadable)
        #expect(H264SPS.parse(rbsp: [UInt8](repeating: 0, count: 64)) == .unreadable)
        #expect(H264SPS.parse(rbsp: [UInt8](repeating: 0xFF, count: 64)) == .unreadable)
        // An SPS id the standard does not have.
        var writer = BitWriter()
        writer.bits(66, 8)
        writer.bits(0, 16)
        writer.ue(40)
        #expect(H264SPS.parse(rbsp: writer.bytes) == .unreadable)
        // A count that would size a loop far beyond the standard's own limit: refused before the loop.
        var counts = BitWriter()
        counts.bits(66, 8)
        counts.bits(0, 8)
        counts.bits(30, 8)
        counts.ue(0)
        counts.ue(0)               // log2_max_frame_num_minus4
        counts.ue(1)               // pic_order_cnt_type 1
        counts.bit(false)
        counts.se(0)
        counts.se(0)
        counts.ue(4_000_000_000)   // num_ref_frames_in_pic_order_cnt_cycle
        #expect(H264SPS.parse(rbsp: counts.bytes) == .unreadable)
    }

    /// A small deterministic generator, so that a failure is the same one every run.
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test("Random bytes, and an SPS with bits flipped, never crash the reader and never read a size no picture has")
    func testFuzz() {
        var random = SplitMix64(state: 0x5EED)
        var violations: [String] = []
        func check(_ facts: H264SPSFacts, _ input: @autoclosure () -> String) {
            var broken = false
            if let width = facts.width, width <= 0 || width > H264SPS.maxPlausibleDimension { broken = true }
            if let height = facts.height, height <= 0 || height > H264SPS.maxPlausibleDimension { broken = true }
            if facts.frameMbsOnly == nil, facts.mbaff != nil || facts.width != nil || facts.height != nil { broken = true }
            if facts.frameMbsOnly == true, facts.mbaff != false { broken = true }
            if broken, violations.count < 5 { violations.append("\(facts) from \(input())") }
        }
        for _ in 0..<20_000 {
            let length = Int(random.next() % 64)
            let bytes = (0..<length).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            check(H264SPS.parse(rbsp: bytes), "random \(bytes)")
            check(firstSPS(in: [0, 0, 0, 1, 0x67] + bytes), "random annex b \(bytes)")
            check(firstSPS(inExtradata: [1, 0x64, 0, 0x28, 0xFF, 0xE1, 0, UInt8(truncatingIfNeeded: length + 1), 0x67] + bytes), "random avcC \(bytes)")
        }
        // A valid high-profile SPS with one, two or three bits flipped: still never a crash.
        let valid = write(Spec(
            profile: 100, scalingLists: [[Int]?](repeating: nil, count: 8), pictureOrderCountType: 1,
            frameMbsOnly: false, mbaff: true, widthInMacroblocks: 120, heightInMapUnits: 34, crop: Crop(bottom: 2)
        )).rbsp
        for _ in 0..<20_000 {
            var bytes = valid
            for _ in 0..<(1 + Int(random.next() % 3)) {
                let bit = Int(random.next() % UInt64(bytes.count * 8))
                bytes[bit / 8] ^= UInt8(0x80 >> (bit % 8))
            }
            check(H264SPS.parse(rbsp: bytes), "flipped \(bytes)")
        }
        #expect(violations.isEmpty, "\(violations)")
    }

    // MARK: - The SPSs of the fixtures

    /// The extradata of the first video stream of a fixture, as libavformat has it.
    private func extradata(of name: String) throws -> [UInt8] {
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&input, try bundledFixture(name).path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        try #require(index >= 0)
        let parameters = try #require(context.pointee.streams[Int(index)]).pointee.codecpar.pointee
        let data = try #require(parameters.extradata)
        return Array(UnsafeBufferPointer(start: data, count: Int(parameters.extradata_size)))
    }

    @Test("The SPS of an interlaced fixture says fields with macroblock-adaptive coding, and the size libavcodec decodes")
    func testTheInterlacedFixturesSPS() throws {
        let reading = try readFirstFrame(of: try bundledFixture("h264_interlaced.mkv"))
        let found = firstSPS(inExtradata: try extradata(of: "h264_interlaced.mkv"))
        #expect(found == H264SPSFacts(frameMbsOnly: false, mbaff: true, width: reading.width, height: reading.height), "\(found)")
        // The second reader agrees about the coding: every picture of such a stream is flagged interlaced.
        #expect(reading.interlaced, "libavcodec does not flag the pictures of this stream as interlaced")
    }

    @Test("The SPS of a progressive fixture says frames, and the size libavcodec decodes")
    func testTheProgressiveFixturesSPS() throws {
        let reading = try readFirstFrame(of: try bundledFixture("h264_aac.mkv"))
        let found = firstSPS(inExtradata: try extradata(of: "h264_aac.mkv"))
        #expect(found == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: reading.width, height: reading.height), "\(found)")
        #expect(!reading.interlaced)
    }

    @Test("The SPS in the keyframe packet of a transport stream is read off the packet's own bytes, to the size libavcodec decodes")
    func testTheSPSOfATransportStreamKeyframe() throws {
        let file = try TransportStreamFixture.load().joined(picturesBeforeKeyframe: 2).stream.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let reading = try readFirstFrame(of: file)

        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&input, file.path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let allocated = try #require(packet)
        var found: H264SPSFacts?
        while found == nil, av_read_frame(context, allocated) >= 0 {
            defer { av_packet_unref(allocated) }
            guard allocated.pointee.stream_index == index, allocated.pointee.flags & AV_PKT_FLAG_KEY != 0,
                  let data = allocated.pointee.data else { continue }
            found = AnnexBScan.firstSPS(in: UnsafeBufferPointer(start: UnsafePointer(data), count: Int(allocated.pointee.size)))
        }
        #expect(found == H264SPSFacts(frameMbsOnly: true, mbaff: false, width: reading.width, height: reading.height), "\(String(describing: found))")
    }
}
