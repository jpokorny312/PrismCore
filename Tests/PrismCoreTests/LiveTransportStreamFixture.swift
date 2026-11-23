import Foundation
import Testing

/// An MPEG transport stream the way a live channel hands it to a client that
/// joins it late: cut at a TS packet boundary somewhere in the middle of a
/// group of pictures, with the first audio frame torn, or with one picture
/// damaged — all made out of the committed `h264_ac3_30s.ts` at test time.
///
/// Made at test time rather than committed because what each test varies is the
/// *join*: where the stream starts and which packet is bad. A committed
/// `.ts` per variant would be a pile of near-identical 800 KB files, and would
/// hide in a binary what the byte surgery here states in code.
///
/// The source stream: H.264 on PID 0x100 with an IDR every 48 frames (24 fps,
/// so every 2 s; the keyframes carry the random-access flag in the adaptation
/// field of their first TS packet), AC-3 mono on PID 0x101 with one 384-byte
/// frame per packet once libavformat has framed it.
struct TransportStreamFixture {

    static let packetSize = 188
    static let videoPID = 0x100
    static let audioPID = 0x101

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// One PES packet start: the TS packet it begins in and whether that packet
    /// carries the random-access indicator (a keyframe, for the video).
    struct PESStart: Equatable {
        let packet: Int
        let isKeyframe: Bool
    }

    private(set) var bytes: [UInt8]

    init(bytes: [UInt8]) throws {
        guard bytes.count % Self.packetSize == 0,
              stride(from: 0, to: bytes.count, by: Self.packetSize).allSatisfy({ bytes[$0] == 0x47 })
        else { throw Failure(description: "not a whole number of TS packets") }
        self.bytes = bytes
    }

    /// The committed fixture, whole: it starts on a keyframe, which is exactly
    /// what a live join never does.
    static func load() throws -> TransportStreamFixture {
        let url = Bundle.module.url(forResource: "Fixtures/h264_ac3_30s.ts", withExtension: nil)
            ?? Bundle.module.url(forResource: "h264_ac3_30s.ts", withExtension: nil, subdirectory: "Fixtures")
        guard let url else { throw Failure(description: "fixture h264_ac3_30s.ts missing from test bundle") }
        return try TransportStreamFixture(bytes: [UInt8](Data(contentsOf: url)))
    }

    var data: Data { Data(bytes) }

    // MARK: - Reading

    /// Every PES start of one PID, in stream order.
    func pesStarts(pid wanted: Int) -> [PESStart] {
        var starts: [PESStart] = []
        for base in stride(from: 0, to: bytes.count, by: Self.packetSize) {
            let pid = (Int(bytes[base + 1] & 0x1F) << 8) | Int(bytes[base + 2])
            guard pid == wanted, bytes[base + 1] & 0x40 != 0 else { continue }
            let hasAdaptation = (bytes[base + 3] >> 4) & 0b10 != 0
            let randomAccess = hasAdaptation && bytes[base + 4] > 0 && bytes[base + 5] & 0x40 != 0
            starts.append(PESStart(packet: base / Self.packetSize, isKeyframe: randomAccess))
        }
        return starts
    }

    /// The offset in `bytes` of the first byte of the PES *payload* of the PES
    /// that starts in TS packet `packet` (past the TS header, the adaptation
    /// field and the PES header).
    func payloadOffset(ofPESStartingIn packet: Int) throws -> Int {
        let base = packet * Self.packetSize
        var offset = base + 4
        if (bytes[base + 3] >> 4) & 0b10 != 0 { offset += 1 + Int(bytes[base + 4]) }
        guard offset + 9 < base + Self.packetSize,
              bytes[offset] == 0, bytes[offset + 1] == 0, bytes[offset + 2] == 1
        else { throw Failure(description: "TS packet \(packet) does not begin a PES") }
        let payload = offset + 9 + Int(bytes[offset + 8])
        guard payload < base + Self.packetSize else { throw Failure(description: "PES header fills TS packet \(packet)") }
        return payload
    }

    /// The presentation time, in seconds, of the PES that starts in TS packet `packet`.
    func presentationSeconds(ofPESStartingIn packet: Int) throws -> Double {
        let base = packet * Self.packetSize
        var offset = base + 4
        if (bytes[base + 3] >> 4) & 0b10 != 0 { offset += 1 + Int(bytes[base + 4]) }
        guard bytes[offset + 7] & 0x80 != 0 else { throw Failure(description: "PES in TS packet \(packet) has no PTS") }
        let b = bytes[(offset + 9)..<(offset + 14)].map(UInt64.init)
        let ticks = ((b[0] >> 1) & 0x07) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1
        return Double(ticks) / 90_000
    }

    // MARK: - Cutting and damaging

    /// The stream as a client that joined `pictures` pictures before the
    /// `keyframe`-th keyframe after the start (1 = the second keyframe, the
    /// first one a join can still reach) would receive it: everything before
    /// that picture's PES is gone, the picture is the first thing in the stream
    /// and refers to pictures nobody has.
    ///
    /// Also returned: the video PES starts of the cut stream, and which of them
    /// is the keyframe.
    func joined(picturesBeforeKeyframe pictures: Int, keyframe: Int = 1) throws
        -> (stream: TransportStreamFixture, videoStarts: [PESStart], keyframeIndex: Int)
    {
        let video = pesStarts(pid: Self.videoPID)
        let keyframes = video.indices.filter { video[$0].isKeyframe }
        guard keyframe < keyframes.count, keyframes[keyframe] - pictures >= 0 else {
            throw Failure(description: "no keyframe \(keyframe) with \(pictures) pictures before it")
        }
        let first = keyframes[keyframe] - pictures
        let cutPacket = video[first].packet
        let stream = try TransportStreamFixture(bytes: Array(bytes[(cutPacket * Self.packetSize)...]))
        let cutVideo = stream.pesStarts(pid: Self.videoPID)
        guard cutVideo.count == video.count - first, cutVideo[pictures].isKeyframe,
              cutVideo[..<pictures].allSatisfy({ !$0.isKeyframe })
        else { throw Failure(description: "the cut did not land where it was meant to") }
        return (stream, cutVideo, pictures)
    }

    /// The stream played `times` times over, end to start: as long as a channel
    /// that has been on for a while is, for a test that needs more bytes than
    /// FFmpeg keeps within reach of a rewind (see `LiveInputTests`). The
    /// timestamps jump back at every join and the continuity counters do not
    /// follow; the demuxer reads on regardless, which is all that is asked of it.
    func repeated(_ times: Int) throws -> TransportStreamFixture {
        try TransportStreamFixture(bytes: Array([[UInt8]](repeating: bytes, count: times).joined()))
    }

    /// Tear the first audio frame of audio PES number `index`: its first two
    /// bytes, the AC-3 sync word, become `FF FF`, which is what a PES looks like
    /// to a decoder when the join landed in the middle of a frame.
    mutating func tearAudioFrame(inPES index: Int) throws {
        let starts = pesStarts(pid: Self.audioPID)
        guard index < starts.count else { throw Failure(description: "no audio PES \(index)") }
        let payload = try payloadOffset(ofPESStartingIn: starts[index].packet)
        guard bytes[payload] == 0x0B, bytes[payload + 1] == 0x77 else {
            throw Failure(description: "audio PES \(index) does not start with an AC-3 sync word")
        }
        bytes[payload] = 0xFF
        bytes[payload + 1] = 0xFF
    }

    /// Make the slice of video PES number `index` undecodable: its first
    /// macroblock address (the first thing in a slice header, an Exp-Golomb
    /// number) becomes one with fifteen leading zero bits — a picture the
    /// decoder rejects as invalid data before it has started on it, whatever the
    /// picture size, and that cannot be mistaken for a start code.
    mutating func breakVideoSlice(inPES index: Int) throws {
        let starts = pesStarts(pid: Self.videoPID)
        guard index < starts.count else { throw Failure(description: "no video PES \(index)") }
        let packet = starts[index].packet
        let payload = try payloadOffset(ofPESStartingIn: packet)
        let end = (packet + 1) * Self.packetSize - 4
        var cursor = payload
        while cursor < end {
            // 00 00 01 + a slice NAL header (type 1 or 5): the slice header follows it.
            if bytes[cursor] == 0, bytes[cursor + 1] == 0, bytes[cursor + 2] == 1,
               [1, 5].contains(bytes[cursor + 3] & 0x1F) {
                bytes[cursor + 4] = 0x00
                bytes[cursor + 5] = 0x01
                return
            }
            cursor += 1
        }
        throw Failure(description: "no slice NAL in the first TS packet of video PES \(index)")
    }

    // MARK: - Moving the sound

    /// The transport packets of one PES (a picture, or a run of audio frames): the
    /// one it starts in and every later packet of its PID up to the next start.
    struct PESUnit {
        /// The index of the TS packet the PES starts in, in the stream it was cut from.
        let firstPacket: Int
        let packets: [[UInt8]]
    }

    /// Every PES of one PID, as the packets that make it up, in stream order.
    func pesUnits(pid wanted: Int) -> [PESUnit] {
        var units: [PESUnit] = []
        var first = 0
        var current: [[UInt8]] = []
        for index in 0..<(bytes.count / Self.packetSize) {
            let base = index * Self.packetSize
            guard (Int(bytes[base + 1] & 0x1F) << 8) | Int(bytes[base + 2]) == wanted else { continue }
            if bytes[base + 1] & 0x40 != 0 {
                if !current.isEmpty { units.append(PESUnit(firstPacket: first, packets: current)) }
                first = index
                current = []
            }
            if !current.isEmpty || bytes[base + 1] & 0x40 != 0 {
                current.append(Array(bytes[base..<(base + Self.packetSize)]))
            }
        }
        if !current.isEmpty { units.append(PESUnit(firstPacket: first, packets: current)) }
        return units
    }

    /// The first packet of each table a demuxer finds the streams by (the service
    /// description, the program association and the program map: every PID that
    /// is neither the picture nor the sound), in the order they first come.
    private func tablePackets() -> [[UInt8]] {
        var seen = Set<Int>()
        var tables: [[UInt8]] = []
        for base in stride(from: 0, to: bytes.count, by: Self.packetSize) {
            let pid = (Int(bytes[base + 1] & 0x1F) << 8) | Int(bytes[base + 2])
            guard pid != Self.videoPID, pid != Self.audioPID, seen.insert(pid).inserted else { continue }
            tables.append(Array(bytes[base..<(base + Self.packetSize)]))
        }
        return tables
    }

    /// The same pictures and the same sound, with the sound later in the stream —
    /// the way a live multiplex carries it, half a second to a second behind the
    /// picture it belongs to: the audio PES that is shown at `t` comes after the
    /// first video PES by which the pictures have reached `t + lag`. (`lag` 0 puts
    /// the sound *ahead* of where the committed file has it, which is a quarter of
    /// a second behind.) Each PID keeps its own order and continuity counters;
    /// the tables are kept once, at the head.
    ///
    /// - Parameters:
    ///   - firstAudioPES: only this many audio PES are kept. Sound that never
    ///     comes is a stream with one, so the demuxer still knows the track.
    ///   - pictures: the stream ends after this many video PES.
    ///   - leadingAudioPES: this many of the audio PES (of those kept) come
    ///     *before the first picture*, straight after the tables — a channel
    ///     entered while its sound is flowing and its next keyframe is still to
    ///     come. The rest follow the pictures as `lag` says. Each audio PES is
    ///     seven AC-3 frames, 224 ms of sound.
    func withAudioBehindThePicture(
        by lag: Double, firstAudioPES: Int? = nil, pictures: Int? = nil, leadingAudioPES: Int = 0
    ) throws -> TransportStreamFixture {
        let video = pesUnits(pid: Self.videoPID)
        var audio = pesUnits(pid: Self.audioPID)
        if let firstAudioPES { audio = Array(audio.prefix(firstAudioPES)) }
        let audioTimes = try audio.map { try presentationSeconds(ofPESStartingIn: $0.firstPacket) }

        var merged = tablePackets()
        for unit in audio.prefix(leadingAudioPES) { merged += unit.packets }
        var nextAudio = min(leadingAudioPES, audio.count)
        var pictureFront = -Double.infinity
        for unit in video.prefix(pictures ?? video.count) {
            merged += unit.packets
            pictureFront = max(pictureFront, try presentationSeconds(ofPESStartingIn: unit.firstPacket))
            while nextAudio < audio.count, audioTimes[nextAudio] + lag <= pictureFront {
                merged += audio[nextAudio].packets
                nextAudio += 1
            }
        }
        return try TransportStreamFixture(bytes: Array(merged.joined()))
    }

    /// The bytes written to a file in the temporary directory, which the caller removes.
    func write() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("prismcore-live-\(UUID().uuidString).ts")
        try data.write(to: url)
        return url
    }
}
