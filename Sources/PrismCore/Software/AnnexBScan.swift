import Foundation

/// What the bytes of one video packet say about themselves: whether they are Annex B
/// at all, which NAL units they hold, and whether the ones a decoder cannot start
/// without (the parameter sets, an IDR picture) are among them.
///
/// Pure: bytes in, a value out, no libav, so that every case of the start (a keyframe
/// that carries no SPS, a packet that is not Annex B, a truncated tail) is a test of
/// bytes and not of a fixture.
struct AccessUnitSummary: Equatable, Sendable {

    /// A start code was found in the first 16 bytes. `false` is "these bytes are not
    /// Annex B" (the length-prefixed H.264 of a Matroska or an MP4, or not a NAL
    /// stream at all) - and then **nothing else here is known**: every other field is
    /// empty or `false`, and means "not looked at", not "absent".
    var isAnnexB: Bool

    /// The NAL unit types in the order they come, at most `AnnexBScan.maxRecordedTypes`
    /// of them (the flags below look at every NAL unit, not only these).
    var nalTypes: [UInt8]

    /// An IDR picture (H.264 type 5; HEVC types 19 and 20).
    var hasIDR: Bool
    /// A sequence parameter set (H.264 type 7; HEVC 33).
    var hasSPS: Bool
    /// A picture parameter set (H.264 type 8; HEVC 34).
    var hasPPS: Bool
    /// A video parameter set. HEVC only (type 32): `false` for H.264, which has none.
    var hasVPS: Bool

    /// The size of the bytes looked at.
    var byteCount: Int

    /// Whether a decoder that has never seen the stream's parameter sets can start on
    /// these bytes: SPS and PPS for H.264, VPS, SPS and PPS for HEVC.
    func carriesParameterSets(for codec: AnnexBScan.Codec) -> Bool {
        switch codec {
        case .h264: return hasSPS && hasPPS
        case .hevc: return hasVPS && hasSPS && hasPPS
        }
    }
}

/// A scan of an Annex B byte stream for its NAL units: the start codes (`00 00 01`,
/// with the extra leading zero of a four-byte one) and the type each NAL unit's first
/// byte names. Never reads a payload: it does not unescape, parse or validate anything
/// past the NAL header, which is all the join and the log line need.
enum AnnexBScan {

    enum Codec: Equatable, Sendable {
        case h264
        case hevc
    }

    /// The NAL unit types are recorded in order up to this many; the flags go on
    /// looking at the rest.
    static let maxRecordedTypes = 32

    /// A start code must open within this many leading bytes for the bytes to be
    /// called Annex B: a packet that begins with a stray byte or two (a cut transport
    /// packet) still is, one that holds a start code only deep inside - the length
    /// bytes of an AVCC packet can make `00 00 01` by chance - is not.
    static let startCodeSearchWindow = 16

    // H.264 `nal_unit_type` (the low five bits of the NAL header byte).
    private enum H264Type {
        static let idrSlice: UInt8 = 5
        static let sps: UInt8 = 7
        static let pps: UInt8 = 8
    }

    // HEVC `nal_unit_type` (bits 1-6 of the first NAL header byte).
    private enum HEVCType {
        static let idrWithRADL: UInt8 = 19
        static let idrWithoutLeadingPictures: UInt8 = 20
        static let vps: UInt8 = 32
        static let sps: UInt8 = 33
        static let pps: UInt8 = 34
    }

    /// - Parameter codec: how to read the NAL header byte: H.264's type sits in its
    ///   low five bits, HEVC's (a two-byte header) in bits 1 to 6 of the first.
    static func summary(of bytes: UnsafeBufferPointer<UInt8>, codec: Codec = .h264) -> AccessUnitSummary {
        var summary = AccessUnitSummary(
            isAnnexB: false, nalTypes: [], hasIDR: false, hasSPS: false, hasPPS: false, hasVPS: false,
            byteCount: bytes.count
        )
        let count = bytes.count
        // A start code and one header byte are the least that says anything.
        guard count >= 4, startCodeOpens(in: bytes, within: startCodeSearchWindow) else { return summary }
        summary.isAnnexB = true

        var index = 0
        while index + 2 < count {
            // A byte above 1 where a start code's third byte would be rules out a
            // start code beginning at this index and at the next two: skip them.
            if bytes[index + 2] > 1 {
                index += 3
                continue
            }
            guard bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 else {
                index += 1
                continue
            }
            let header = index + 3
            index = header
            // A start code at the very end names no NAL unit. One whose forbidden
            // bit is set is no NAL unit either (a corrupt header: Annex B escapes
            // every `00 00 01` inside a payload, so this is a real start code with
            // garbage behind it) and is not counted as anything.
            guard header < count, bytes[header] & 0x80 == 0 else { continue }
            let type = nalType(of: bytes[header], codec: codec)
            if summary.nalTypes.count < maxRecordedTypes { summary.nalTypes.append(type) }
            switch codec {
            case .h264:
                switch type {
                case H264Type.idrSlice: summary.hasIDR = true
                case H264Type.sps: summary.hasSPS = true
                case H264Type.pps: summary.hasPPS = true
                default: break
                }
            case .hevc:
                switch type {
                case HEVCType.idrWithRADL, HEVCType.idrWithoutLeadingPictures: summary.hasIDR = true
                case HEVCType.vps: summary.hasVPS = true
                case HEVCType.sps: summary.hasSPS = true
                case HEVCType.pps: summary.hasPPS = true
                default: break
                }
            }
        }
        return summary
    }

    /// What a live join does with a video packet it has been handed, before any decoder
    /// has seen the stream.
    enum JoinDecision: Equatable, Sendable {
        /// The decoder starts here: this is the packet it is given first.
        case join
        /// Not a keyframe: it refers to pictures nobody has, and the decoder is not given it.
        case skipNotKeyframe
        /// A keyframe, but one that carries no parameter sets, in a stream whose probe found
        /// none either: a decoder started on it has never seen them and cannot decode
        /// what follows (VideoToolbox cannot even set itself up). Passed over - and
        /// counted, because this is the one case in which the old rule would have started.
        case skipWaitingForParameterSets
    }

    /// The join's rule for one packet.
    ///
    /// A keyframe flag is the first condition, as it always was (libavformat's flag: the
    /// random access indicator of a transport stream, or the parser's verdict). **When the
    /// stream has no extradata** (`needsParameterSets`: the probe ended before the first
    /// parameter sets came, so the decoder has none of its own) the keyframe's bytes have
    /// to carry them too: SPS and PPS, and the VPS for HEVC.
    ///
    /// The scan can say nothing about bytes that are not Annex B (the length-prefixed
    /// H.264 of a Matroska has its parameter sets in the extradata, which is what the
    /// rule is for the absence of), about an empty packet, or about a codec with no NAL
    /// units to look into: for those the rule stays the old one - the flag alone.
    ///
    /// - Parameters:
    ///   - isKeyframe: `AV_PKT_FLAG_KEY` on the packet.
    ///   - needsParameterSets: the stream is H.264 or HEVC and its `extradata_size` is 0.
    ///   - summary: the scan of the packet's bytes, `nil` when it was not (or could not be) made.
    static func joinDecision(
        isKeyframe: Bool, needsParameterSets: Bool, summary: AccessUnitSummary?, codec: Codec?
    ) -> JoinDecision {
        guard isKeyframe else { return .skipNotKeyframe }
        guard needsParameterSets, let summary, summary.isAnnexB, let codec else { return .join }
        return summary.carriesParameterSets(for: codec) ? .join : .skipWaitingForParameterSets
    }

    /// The type a NAL header's first byte names.
    static func nalType(of headerByte: UInt8, codec: Codec) -> UInt8 {
        switch codec {
        case .h264: return headerByte & 0x1F
        case .hevc: return (headerByte >> 1) & 0x3F
        }
    }

    /// Whether `00 00 01` lies inside the first `window` bytes. (A four-byte start
    /// code is the same three bytes with a zero in front, so it is found by this.)
    static func startCodeOpens(in bytes: UnsafeBufferPointer<UInt8>, within window: Int) -> Bool {
        let limit = min(bytes.count, window)
        guard limit >= 3 else { return false }
        for index in 0...(limit - 3) where bytes[index] == 0 && bytes[index + 1] == 0 && bytes[index + 2] == 1 {
            return true
        }
        return false
    }
}
