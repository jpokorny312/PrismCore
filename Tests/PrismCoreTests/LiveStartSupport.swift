import Testing
import Foundation
import CoreMedia
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// The events that are measurements of a start rather than moments of it
/// (`firstAccessUnit`, `firstPictureFields`, `routedByParameterSets`) carry numbers
/// that depend on the stream. The tests that pin the **order** of a start's events
/// (`LiveGateTests`) compare them with those numbers blanked, so that an order test
/// does not need to know how big the first keyframe of a fixture is; what the
/// numbers say is pinned where the events are made (`LiveStartEventsTests`).
extension LiveEvent {
    static let blankedFirstAccessUnit = LiveEvent.firstAccessUnit(
        key: false, idr: false, sps: false, pps: false, byteCount: 0
    )
    static let blankedFirstPictureFields = LiveEvent.firstPictureFields(
        interlaced: false, topFieldFirst: false, width: 0, height: 0
    )
    static let blankedRoutedByParameterSets = LiveEvent.routedByParameterSets(
        interlacedCoding: false, hardwareOff: false, width: nil, height: nil
    )

    /// This event with the numbers of a measurement blanked (anything else as it is).
    var blanked: LiveEvent {
        switch self {
        case .firstAccessUnit: return .blankedFirstAccessUnit
        case .firstPictureFields: return .blankedFirstPictureFields
        case .routedByParameterSets: return .blankedRoutedByParameterSets
        default: return self
        }
    }
}

extension EventLog {
    /// What the pipeline told, in order, with the measurements' numbers blanked.
    var moments: [LiveEvent] { events.map(\.blanked) }
}

/// The monotonic clock of a pipeline under test (`SoftwarePlaybackPipeline.Timing.now`),
/// by hand: it starts at a value the test chose and moves on by `step` every time it
/// is read, so that "the pipeline waited three seconds" is a number of readings and not
/// three seconds of a test. Every reading is written down, in order.
final class TickingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var next: UInt64
    private let step: UInt64
    private var stored: [UInt64] = []

    /// - Parameters:
    ///   - start: the first reading, in nanoseconds.
    ///   - stepMilliseconds: what each reading adds to the next.
    init(start: UInt64, stepMilliseconds: UInt64) {
        next = start
        step = stepMilliseconds * 1_000_000
    }

    var now: @Sendable () -> UInt64 {
        { [self] in
            lock.withLock {
                let reading = next
                stored.append(reading)
                next += step
                return reading
            }
        }
    }

    /// Every reading, oldest first.
    var readings: [UInt64] { lock.withLock { stored } }
    /// The newest reading, `nil` if the clock has not been read.
    var last: UInt64? { lock.withLock { stored.last } }
}

/// A loopback relay for one transport stream: every request gets the whole stream as a plain
/// 200, no `Accept-Ranges` - what the app's own relay in front of a tuner does. The input FFmpeg
/// opens on it reports that it cannot seek, so a live pipeline adopts it where the probe left it
/// (no rewind, no second open): what a live channel is. A file on disk is seekable, and a pipeline
/// that loads one **rewinds** it - another start, with other packets - so a test of how a live
/// stream is joined must not use one.
struct StreamRelay {
    let origin: ScriptedHTTPServer
    let url: URL

    static func start(serving stream: TransportStreamFixture) async throws -> StreamRelay {
        let body = stream.data
        let origin = try ScriptedHTTPServer { _ in
            .respond(status: 200, headers: ["Content-Type": "video/mp2t"], body: body)
        }
        let root = try await origin.start()
        return StreamRelay(origin: origin, url: root.appendingPathComponent("live.ts"))
    }

    func stop() { origin.stop() }
}

/// A live pipeline on recording renderers and the CPU decoder (one deterministic route),
/// with its events written down: what the tests of a start load a stream into. `live`
/// nil is a film. A `clock` replaces the pipeline's own (`Timing.now`).
struct StartRig {
    let pipeline: SoftwarePlaybackPipeline
    let video: RecordingVideoSink
    let audio: RecordingAudioSink
    let events: EventLog

    /// - Parameter allowHardware: the decoder may open VideoToolbox (off by default: the CPU is the
    ///   one deterministic route, and a test that is about the hardware says so).
    init(live: LiveTuning?, clock: TickingClock? = nil, allowHardware: Bool = false) {
        video = RecordingVideoSink()
        audio = RecordingAudioSink()
        events = EventLog()
        let manual = ManualTiming()
        let timing = clock.map { SoftwarePlaybackPipeline.Timing.manual(manual, clock: $0) } ?? manual.timing
        pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: LockedTimeline(),
            allowHardwareDecode: allowHardware, live: live, timing: timing
        )
        let log = events
        pipeline.onLiveEvent = { log.record($0) }
        if clock != nil {
            // The libav scope (P3) counts its ten seconds on the clock it begins with, and a
            // live `load` begins it with `Timing.now`: every packet would then read the
            // ticking clock once more and move the readings the tests count. A scope that has
            // already begun, on a still clock and a tap of its own, keeps the ticking clock to
            // the start's logic (`beginLibavScope` keeps a scope a test put there, and its
            // `begin` runs once).
            let scope = LibavPipelineScope(tap: LibavLogTap(levels: LibavTestLevel().control))
            scope.begin(now: LibavTestClock().now)
            pipeline.libavScope = scope
        }
    }

    /// The renderers play out what they hold and ask for more, `rounds` times.
    func playOn(rounds: Int) {
        pipeline.play()
        for _ in 0..<rounds {
            pipeline.waitForFeedQueue()
            video.playOut()
            audio.playOut()
        }
        pipeline.waitForFeedQueue()
    }

    /// The presentation time of the first picture the renderer was given.
    var firstPictureSeconds: Double? {
        video.enqueued.first.map { CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)) }
    }

    /// The error a `load` ends with, if it does.
    static func failure(of load: () throws -> Void) -> (any Error)? {
        do { try load() } catch { return error }
        return nil
    }
}

extension SoftwarePlaybackPipeline.Timing {
    /// A timing seam whose timers and sleeps are written down and never run (like
    /// `ManualTiming`'s) and whose clock is the given one.
    static func manual(_ manual: ManualTiming, clock: TickingClock) -> SoftwarePlaybackPipeline.Timing {
        var timing = manual.timing
        timing.now = clock.now
        return timing
    }
}

extension TransportStreamFixture {
    /// The stream with the parameter sets of some keyframes taken out: the SPS and the
    /// PPS of each of them become filler data (NAL type 12, which every decoder passes
    /// over) in place, so that the transport packets, the picture and every offset stay
    /// where they were. What a decoder - and the demuxer's analysis - sees of such a
    /// keyframe is an IDR picture that refers to parameter sets it was never given: the
    /// keyframe flag is set (the random-access indicator is untouched) and the bytes
    /// carry no SPS and no PPS.
    ///
    /// The fixture's keyframes hold both in the first transport packet of their PES
    /// (an access unit delimiter, the SPS, the PPS, then the picture), which is where
    /// this looks; a keyframe that does not is a finding, not a skip.
    ///
    /// - Parameter keyframes: which keyframes of this stream, counted from its start
    ///   (0 is the first one it holds); `nil` is every keyframe.
    func withoutParameterSets(inKeyframes keyframes: Set<Int>? = nil) throws -> TransportStreamFixture {
        var patched = bytes
        let starts = pesStarts(pid: Self.videoPID).filter(\.isKeyframe)
        if let keyframes {
            guard keyframes.allSatisfy({ $0 < starts.count }) else {
                throw Failure(description: "the stream holds \(starts.count) keyframes, not \(keyframes.sorted())")
            }
        }
        for (ordinal, start) in starts.enumerated() where keyframes?.contains(ordinal) ?? true {
            let end = (start.packet + 1) * Self.packetSize
            var cursor = try payloadOffset(ofPESStartingIn: start.packet)
            var taken = 0
            while cursor + 3 < end {
                guard bytes[cursor] == 0, bytes[cursor + 1] == 0, bytes[cursor + 2] == 1 else {
                    cursor += 1
                    continue
                }
                let type = bytes[cursor + 3] & 0x1F
                if type == 7 || type == 8 {
                    patched[cursor + 3] = (bytes[cursor + 3] & 0xE0) | 12
                    taken += 1
                }
                cursor += 3
            }
            guard taken == 2 else {
                throw Failure(description: "keyframe \(ordinal) holds \(taken) parameter sets in its first transport packet, not an SPS and a PPS")
            }
        }
        return try TransportStreamFixture(bytes: patched)
    }
}

// MARK: - Fixtures and decoders

/// A committed fixture of the test bundle, by file name.
func bundledFixture(_ name: String) throws -> URL {
    let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
        ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
    return try #require(url, "fixture \(name) missing from test bundle")
}

/// A video decoder on the first video stream of a fixture, made the way the pipeline makes one
/// (the stream's parameters are copied, so the demuxer is closed again at once).
func makeFixtureDecoder(
    _ name: String,
    allowHardware: Bool,
    deinterlace: Bool = false,
    live: LiveTuning?,
    onHardwareFallback: (@Sendable (Int32) -> Void)? = nil,
    onHardwareRetry: (@Sendable (Int32) -> Void)? = nil,
    mayRetryHardware: (@Sendable () -> Bool)? = nil,
    onHardwareRefused: (@Sendable (String) -> Void)? = nil
) throws -> SoftwareVideoDecoder {
    var input: UnsafeMutablePointer<AVFormatContext>?
    try FFmpegError.check(avformat_open_input(&input, try bundledFixture(name).path, nil, nil), "avformat_open_input")
    defer { avformat_close_input(&input) }
    let context = try #require(input)
    try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
    let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
    try #require(index >= 0, "no video stream in \(name)")
    let stream = try #require(context.pointee.streams[Int(index)])
    return try SoftwareVideoDecoder(
        codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base,
        averageFrameRate: stream.pointee.avg_frame_rate, sampleAspectRatio: stream.pointee.sample_aspect_ratio,
        allowHardware: allowHardware, deinterlace: deinterlace, live: live,
        onHardwareFallback: onHardwareFallback, onHardwareRetry: onHardwareRetry,
        mayRetryHardware: mayRetryHardware, onHardwareRefused: onHardwareRefused
    )
}

/// Feeds the video packets of a fixture to the decoder until `wanted` pictures have come out
/// (or the file ends), and says how many did. `onPicture` is called for each, in the order they
/// are emitted.
@discardableResult
func feedFixture(
    _ name: String, to decoder: SoftwareVideoDecoder, untilPictures wanted: Int, onPicture: () -> Void = {}
) throws -> Int {
    var input: UnsafeMutablePointer<AVFormatContext>?
    try FFmpegError.check(avformat_open_input(&input, try bundledFixture(name).path, nil, nil), "avformat_open_input")
    defer { avformat_close_input(&input) }
    let context = try #require(input)
    try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
    let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
    var packet = av_packet_alloc()
    defer { av_packet_free(&packet) }
    let allocated = try #require(packet)
    var pictures = 0
    while pictures < wanted, av_read_frame(context, allocated) >= 0 {
        defer { av_packet_unref(allocated) }
        guard allocated.pointee.stream_index == index else { continue }
        try decoder.decode(allocated, emit: { _ in
            pictures += 1
            onPicture()
        })
    }
    return pictures
}

/// Whether this machine opens H.264 on VideoToolbox in a decoder made as the pipeline makes
/// one. The tests of the hardware are about VideoToolbox: on a machine that has none they are
/// not run (they show as skipped), they are not made to pass.
enum VideoToolboxAvailability {
    static let h264: Bool = {
        guard let decoder = try? makeFixtureDecoder("h264_aac.mkv", allowHardware: true, live: LiveTuning()) else {
            return false
        }
        defer { decoder.close() }
        return decoder.route == .videoToolboxZeroCopy
    }()
}

/// What libavcodec says about the first picture of a fixture's video stream, **read in the
/// test with a decoder of the test's own** on the CPU - the second reader of the same bytes: the
/// numbers the pipeline reports are compared with these and not with a belief about the file.
struct FirstFrameReading: Equatable {
    let interlaced: Bool
    let topFieldFirst: Bool
    let width: Int
    let height: Int
    let pixelFormatName: String
}

func readFirstFrame(of url: URL) throws -> FirstFrameReading {
    var input: UnsafeMutablePointer<AVFormatContext>?
    try FFmpegError.check(avformat_open_input(&input, url.path, nil, nil), "avformat_open_input")
    defer { avformat_close_input(&input) }
    let context = try #require(input)
    try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
    let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
    try #require(index >= 0, "no video stream in \(url.lastPathComponent)")
    let stream = try #require(context.pointee.streams[Int(index)])
    let codec = try #require(avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id))
    var decoderContext = avcodec_alloc_context3(codec)
    defer { avcodec_free_context(&decoderContext) }
    let decoder = try #require(decoderContext)
    try FFmpegError.check(avcodec_parameters_to_context(decoder, stream.pointee.codecpar), "avcodec_parameters_to_context")
    try FFmpegError.check(avcodec_open2(decoder, codec, nil), "avcodec_open2")
    var packet = av_packet_alloc()
    defer { av_packet_free(&packet) }
    var frame = av_frame_alloc()
    defer { av_frame_free(&frame) }
    let allocatedPacket = try #require(packet)
    let allocatedFrame = try #require(frame)
    while av_read_frame(context, allocatedPacket) >= 0 {
        defer { av_packet_unref(allocatedPacket) }
        guard allocatedPacket.pointee.stream_index == index else { continue }
        // A packet the decoder cannot use (a stream joined before its keyframe) is not the first picture.
        guard avcodec_send_packet(decoder, allocatedPacket) >= 0 else { continue }
        if avcodec_receive_frame(decoder, allocatedFrame) == 0 {
            let name = av_get_pix_fmt_name(AVPixelFormat(rawValue: allocatedFrame.pointee.format)).map { String(cString: $0) }
            return FirstFrameReading(
                interlaced: allocatedFrame.pointee.flags & AV_FRAME_FLAG_INTERLACED != 0,
                topFieldFirst: allocatedFrame.pointee.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0,
                width: Int(allocatedFrame.pointee.width),
                height: Int(allocatedFrame.pointee.height),
                pixelFormatName: name ?? "unknown"
            )
        }
    }
    throw TransportStreamFixture.Failure(description: "no picture in \(url.lastPathComponent)")
}
