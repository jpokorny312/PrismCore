import Testing
import Foundation
@testable import PrismCore

/// What the join and the log line know of a video packet's bytes (`AnnexBScan`): pure
/// bytes in, a summary out. The NAL units here are only headers and a few payload
/// bytes - the scan reads no payload, so a real picture would prove nothing more -
/// and no payload byte is a zero, because a `00 00 01` inside a payload is a start code.
@Suite("Annex B scan")
struct AnnexBScanTests {

    private let fourByteStart: [UInt8] = [0, 0, 0, 1]
    private let threeByteStart: [UInt8] = [0, 0, 1]
    private let payload: [UInt8] = [0xAB, 0xCD, 0xEF]

    // H.264 NAL headers: nal_ref_idc 3 (or 2 for a slice that is a reference) and the type.
    private let h264SPS: UInt8 = 0x67
    private let h264PPS: UInt8 = 0x68
    private let h264IDR: UInt8 = 0x65
    private let h264Slice: UInt8 = 0x41
    private let h264SEI: UInt8 = 0x06
    private let h264AUD: UInt8 = 0x09

    private func scan(_ bytes: [UInt8], codec: AnnexBScan.Codec = .h264) -> AccessUnitSummary {
        bytes.withUnsafeBufferPointer { AnnexBScan.summary(of: $0, codec: codec) }
    }

    /// A NAL unit behind a start code of the length asked for.
    private func nal(_ header: UInt8..., startCode: [UInt8]? = nil) -> [UInt8] {
        (startCode ?? fourByteStart) + header + payload
    }

    @Test("A packet with an SPS, a PPS and an IDR picture says all three, in order")
    func testSPSPPSAndIDRAreAllFound() {
        let bytes = nal(h264SPS) + nal(h264PPS) + nal(h264IDR)
        let summary = scan(bytes)
        #expect(summary.isAnnexB)
        #expect(summary.nalTypes == [7, 8, 5])
        #expect(summary.hasSPS)
        #expect(summary.hasPPS)
        #expect(summary.hasIDR)
        #expect(!summary.hasVPS, "H.264 has no VPS")
        #expect(summary.byteCount == bytes.count)
        #expect(summary.carriesParameterSets(for: .h264))
    }

    @Test("An SPS alone is not parameter sets, and neither is a PPS alone: each is told from the other")
    func testAnSPSAloneAndAPPSAloneAreToldApart() {
        // Mutant guard: a scan that reads type 7 as type 8 passes the test above and fails here.
        let spsOnly = scan(nal(h264SPS) + nal(h264IDR))
        #expect(spsOnly.hasSPS)
        #expect(!spsOnly.hasPPS)
        #expect(!spsOnly.carriesParameterSets(for: .h264))
        let ppsOnly = scan(nal(h264PPS) + nal(h264IDR))
        #expect(!ppsOnly.hasSPS)
        #expect(ppsOnly.hasPPS)
        #expect(!ppsOnly.carriesParameterSets(for: .h264))
    }

    @Test("An IDR picture alone is an IDR and nothing a decoder can start from")
    func testAnIDRAloneHasNoParameterSets() {
        let summary = scan(nal(h264IDR, startCode: threeByteStart))
        #expect(summary.isAnnexB)
        #expect(summary.nalTypes == [5])
        #expect(summary.hasIDR)
        #expect(!summary.hasSPS && !summary.hasPPS)
        #expect(!summary.carriesParameterSets(for: .h264))
    }

    @Test("A P slice is none of them")
    func testAPSliceIsNothingAStartCanUse() {
        let summary = scan(nal(h264Slice, 0x9A))
        #expect(summary.isAnnexB)
        #expect(summary.nalTypes == [1])
        #expect(!summary.hasIDR && !summary.hasSPS && !summary.hasPPS)
    }

    @Test("Three-byte and four-byte start codes are both found, in the order they come")
    func testThreeAndFourByteStartCodesAreBothFound() {
        let bytes = nal(h264AUD, 0xF0, startCode: fourByteStart)
            + nal(h264SEI, startCode: threeByteStart)
            + nal(h264SPS, startCode: threeByteStart)
            + nal(h264PPS, startCode: fourByteStart)
            + nal(h264IDR, startCode: threeByteStart)
        let summary = scan(bytes)
        #expect(summary.nalTypes == [9, 6, 7, 8, 5])
        #expect(summary.carriesParameterSets(for: .h264))
        #expect(summary.hasIDR)
    }

    @Test("Bytes with no start code in the first 16 are not Annex B, and then say nothing else")
    func testBytesWithoutAStartCodeAreNotAnnexB() {
        // Length-prefixed H.264 (what a Matroska or an MP4 holds): a 4-byte length, then a NAL unit.
        let avcc: [UInt8] = [0, 0, 0, 5, h264IDR, 0xAB, 0xCD, 0xEF, 0x11]
        let length = scan(avcc)
        #expect(!length.isAnnexB)
        #expect(length.nalTypes.isEmpty)
        #expect(!length.hasIDR && !length.hasSPS && !length.hasPPS && !length.hasVPS)
        #expect(length.byteCount == avcc.count, "the size is the size of the bytes, Annex B or not")

        // No zero byte at all.
        #expect(!scan([UInt8](repeating: 0xAB, count: 64)).isAnnexB)

        // The window is the first 16 bytes: a start code whose three bytes end at index 15 is inside it,
        // one that ends at index 16 is not - and the SPS behind it is then not looked for.
        let filler: [UInt8] = [UInt8](repeating: 0xAB, count: 13)
        let atTheEdge = filler + threeByteStart + [h264SPS] + payload
        #expect(scan(atTheEdge).isAnnexB)
        #expect(scan(atTheEdge).hasSPS)
        let pastTheEdge = [UInt8](repeating: 0xAB, count: 14) + threeByteStart + [h264SPS] + payload
        #expect(!scan(pastTheEdge).isAnnexB)
        #expect(!scan(pastTheEdge).hasSPS, "a packet that is not Annex B is not read for what it holds")
    }

    @Test("A packet that begins with a stray byte before its first start code is still Annex B")
    func testAStrayByteBeforeTheFirstStartCodeIsStillAnnexB() {
        let bytes: [UInt8] = [0xAB, 0xCD] + nal(h264SPS) + nal(h264PPS) + nal(h264IDR)
        let summary = scan(bytes)
        #expect(summary.isAnnexB)
        #expect(summary.nalTypes == [7, 8, 5])
    }

    @Test("A truncated tail never reads past the end and names no NAL unit it did not see")
    func testATruncatedTailIsHandled() {
        // A start code at the very end names no NAL unit: only the SPS in front of it is found.
        let startCodeAtTheEnd = nal(h264SPS) + threeByteStart
        #expect(scan(startCodeAtTheEnd).nalTypes == [7])
        // …and so does a start code cut after its first two bytes.
        #expect(scan(nal(h264SPS) + [0, 0]).nalTypes == [7])
        // A NAL header with no payload behind it is a NAL unit.
        let headerOnly = scan(threeByteStart + [h264SPS])
        #expect(headerOnly.isAnnexB)
        #expect(headerOnly.nalTypes == [7])
        #expect(headerOnly.hasSPS)
        // A payload cut short is still the type it started as.
        let cut = scan(nal(h264SPS) + nal(h264IDR).dropLast(2))
        #expect(cut.nalTypes == [7, 5])
        // Too little to say anything: nothing, and no crash.
        #expect(!scan([]).isAnnexB)
        #expect(!scan([0]).isAnnexB)
        #expect(!scan([0, 0, 1]).isAnnexB, "a start code with no byte behind it is no NAL unit")
        #expect(scan([0, 0, 1, h264SPS]).hasSPS)
    }

    @Test("A header with its forbidden bit set is no NAL unit, and does not count as an SPS")
    func testAHeaderWithTheForbiddenBitSetIsNoNALUnit() {
        let corrupt = scan(nal(h264SPS | 0x80) + nal(h264PPS))
        #expect(corrupt.isAnnexB)
        #expect(!corrupt.hasSPS)
        #expect(corrupt.nalTypes == [8], "the corrupt unit is not recorded either")
    }

    @Test("HEVC types come from the first header byte: VPS, SPS, PPS and the two IDR types")
    func testHEVCTypesAreReadFromTheFirstHeaderByte() {
        // HEVC headers are two bytes: type in bits 1-6 of the first, layer and temporal id in the rest.
        let vps: [UInt8] = [0x40, 0x01]
        let sps: [UInt8] = [0x42, 0x01]
        let pps: [UInt8] = [0x44, 0x01]
        let idrWithRADL: [UInt8] = [0x26, 0x01]
        let idrWithoutLeading: [UInt8] = [0x28, 0x01]
        let cra: [UInt8] = [0x2A, 0x01]
        let trail: [UInt8] = [0x02, 0x01]
        func nal(_ header: [UInt8]) -> [UInt8] { fourByteStart + header + payload }

        let all = scan(nal(vps) + nal(sps) + nal(pps) + nal(idrWithRADL), codec: .hevc)
        #expect(all.nalTypes == [32, 33, 34, 19])
        #expect(all.hasVPS && all.hasSPS && all.hasPPS && all.hasIDR)
        #expect(all.carriesParameterSets(for: .hevc))

        #expect(scan(nal(idrWithoutLeading), codec: .hevc).hasIDR, "IDR_N_LP is an IDR too")
        #expect(!scan(nal(cra), codec: .hevc).hasIDR, "a CRA picture is a random access point and not an IDR")
        #expect(!scan(nal(trail), codec: .hevc).hasIDR)

        // HEVC parameter sets without the VPS are not enough for a decoder that has seen nothing.
        let noVPS = scan(nal(sps) + nal(pps) + nal(idrWithRADL), codec: .hevc)
        #expect(noVPS.hasSPS && noVPS.hasPPS && !noVPS.hasVPS)
        #expect(!noVPS.carriesParameterSets(for: .hevc))

        // The codec matters: the same bytes read as H.264 are other NAL units (0x42 is type 2 there).
        let asH264 = scan(nal(vps) + nal(sps) + nal(pps) + nal(idrWithRADL), codec: .h264)
        #expect(!asH264.hasSPS && !asH264.hasPPS && !asH264.hasVPS)
    }

    @Test("Only the first 32 NAL types are recorded, and every NAL unit still counts for the flags")
    func testOnlyTheFirst32TypesAreRecorded() {
        var bytes: [UInt8] = []
        for _ in 0..<40 { bytes += nal(h264SEI) }
        bytes += nal(h264SPS) + nal(h264PPS) + nal(h264IDR)
        let summary = scan(bytes)
        #expect(summary.nalTypes.count == AnnexBScan.maxRecordedTypes)
        #expect(summary.nalTypes.allSatisfy { $0 == 6 }, "the recorded ones are the first ones")
        #expect(summary.hasSPS && summary.hasPPS && summary.hasIDR, "the flags read the whole packet")
    }

    @Test("The scan is bounded by the bytes it is given: a large packet with one SPS in the middle")
    func testALargePacketIsScannedWhole() {
        var bytes: [UInt8] = []
        bytes += nal(h264AUD, 0xF0)
        bytes += threeByteStart + [h264Slice] + [UInt8](repeating: 0x55, count: 200_000)
        bytes += nal(h264SPS) + nal(h264PPS)
        bytes += threeByteStart + [h264IDR] + [UInt8](repeating: 0x77, count: 100_000)
        let summary = scan(bytes)
        #expect(summary.nalTypes == [9, 1, 7, 8, 5])
        #expect(summary.byteCount == bytes.count)
    }
}
