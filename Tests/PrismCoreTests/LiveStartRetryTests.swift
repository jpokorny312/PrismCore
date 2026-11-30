import Testing
import Foundation
import CoreMedia
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// A live start whose **hardware decode fails on the first picture** (B1.2): VideoToolbox is
/// opened once more - if the host's start budget has room for it - and in both cases the join
/// begins again, so that the decoder that was opened anew starts at a keyframe and not on the
/// pictures that refer to the one it never saw.
///
/// The decoder's side is tested through its seam (`recoverFromHardwareFailure(code:)`, the same
/// call the three failing places make) with codes of the test's own; the pipeline's side through
/// a stream whose first keyframes have their slice damaged, which is how a hardware decode is
/// made to fail for real. The tests of the hardware need a machine with VideoToolbox and say so
/// (`VideoToolboxAvailability`): on one that has none they are skipped, not passed.
@Suite("Live start retry", .serialized)
struct LiveStartRetryTests {

    // MARK: - Helpers

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    /// What a decoder told its owner, in order.
    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func record(_ entry: String) { lock.withLock { stored.append(entry) } }
        var entries: [String] { lock.withLock { stored } }
    }

    /// The owner's answer to "may VideoToolbox be tried again", and how often it was asked.
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private let answer: Bool
        private var asked = 0
        init(answer: Bool) { self.answer = answer }
        func ask() -> Bool {
            lock.withLock { asked += 1 }
            return answer
        }
        var count: Int { lock.withLock { asked } }
    }

    /// A decoder on the h264 fixture's video stream, made the way the pipeline makes one, on the
    /// hardware where there is some.
    private func makeDecoder(live: LiveTuning?, told: Told, asked: Asked? = nil) throws -> SoftwareVideoDecoder {
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(
            avformat_open_input(&input, try fixture("h264_aac.mkv").path, nil, nil), "avformat_open_input"
        )
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let stream = try #require(context.pointee.streams[Int(index)])
        var mayRetry: (@Sendable () -> Bool)?
        if let asked { mayRetry = { asked.ask() } }
        return try SoftwareVideoDecoder(
            codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base,
            averageFrameRate: stream.pointee.avg_frame_rate, sampleAspectRatio: stream.pointee.sample_aspect_ratio,
            allowHardware: true, live: live,
            onHardwareFallback: { told.record("fell back \($0)") },
            onHardwareRetry: { told.record("retried \($0)") },
            mayRetryHardware: mayRetry
        )
    }

    /// Feeds the fixture's packets to the decoder until it has made a picture.
    private func feedUntilAPicture(_ decoder: SoftwareVideoDecoder) throws {
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(
            avformat_open_input(&input, try fixture("h264_aac.mkv").path, nil, nil), "avformat_open_input"
        )
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let allocated = try #require(packet)
        var pictures = 0
        while pictures == 0, av_read_frame(context, allocated) >= 0 {
            defer { av_packet_unref(allocated) }
            guard allocated.pointee.stream_index == index else { continue }
            try decoder.decode(allocated, emit: { _ in pictures += 1 })
        }
        try #require(pictures > 0, "the decoder made no picture out of the fixture")
    }

    /// A packet no H.264 decoder can use - 64 bytes of 0xFF - the way a hardware decode is made to fail.
    private func withBrokenPacket(_ body: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let allocated = try #require(packet)
        try FFmpegError.check(av_new_packet(allocated, 64), "av_new_packet")
        memset(allocated.pointee.data, 0xFF, 64)
        try body(allocated)
    }

    private let sentinel: Int32 = -559_038_737
    private let anotherSentinel: Int32 = -559_038_736

    // MARK: - The decoder

    @Test("The first failure before any picture opens VideoToolbox once more: said as a retry, the route still the hardware's, a rejoin asked for",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testTheFirstFailureBeforeAPictureIsRetried() throws {
        let told = Told()
        let asked = Asked(answer: true)
        let decoder = try makeDecoder(live: LiveTuning(), told: told, asked: asked)
        defer { decoder.close() }
        try #require(decoder.route == .videoToolboxZeroCopy)

        #expect(try decoder.recoverFromHardwareFailure(code: sentinel), "the failure was not handled")
        #expect(told.entries == ["retried \(sentinel)"], "told \(told.entries)")
        #expect(decoder.route == .videoToolboxZeroCopy, "the retry is on the hardware")
        #expect(decoder.routeDescription.contains("videotoolbox"), "\(decoder.routeDescription)")
        #expect(asked.count == 1, "the budget was asked \(asked.count) times")
        // The packet that failed is gone and the new context has never seen the stream: the owner
        // starts the join again - once.
        #expect(decoder.needsRejoin)
        #expect(decoder.consumeRejoin())
        #expect(!decoder.consumeRejoin(), "the rejoin is asked for once")
    }

    @Test("The second failure is the fallback to the CPU, with its code, and asks for the rejoin again",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testTheSecondFailureFallsBackToTheCPU() throws {
        let told = Told()
        let asked = Asked(answer: true)
        let decoder = try makeDecoder(live: LiveTuning(), told: told, asked: asked)
        defer { decoder.close() }

        #expect(try decoder.recoverFromHardwareFailure(code: sentinel))
        _ = decoder.consumeRejoin()
        #expect(try decoder.recoverFromHardwareFailure(code: anotherSentinel))
        #expect(told.entries == ["retried \(sentinel)", "fell back \(anotherSentinel)"], "told \(told.entries)")
        #expect(decoder.route == .softwareCopy)
        #expect(decoder.needsRejoin, "the CPU decoder has not seen the parameter sets either")
        #expect(asked.count == 1, "the budget is asked for the retry and for nothing else: asked \(asked.count) times")
        // The latch holds: a decoder that has given up has nothing more to give up.
        #expect(try decoder.recoverFromHardwareFailure(code: sentinel) == false)
        #expect(told.entries.count == 2)
    }

    @Test("A failure too late for the budget is the fallback at once: no retry, the CPU, the rejoin",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testAFailureTooLateForTheBudgetIsNotRetried() throws {
        let told = Told()
        let asked = Asked(answer: false)
        let decoder = try makeDecoder(live: LiveTuning(), told: told, asked: asked)
        defer { decoder.close() }

        #expect(try decoder.recoverFromHardwareFailure(code: sentinel))
        #expect(asked.count == 1)
        #expect(told.entries == ["fell back \(sentinel)"], "told \(told.entries)")
        #expect(decoder.route == .softwareCopy)
        #expect(decoder.needsRejoin, "a fallback starts the join again as well")
    }

    @Test("A failure after a picture is the old behaviour: the CPU at once, the budget not even asked, the rejoin",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testAFailureAfterAPictureIsTheFallbackAtOnce() throws {
        let told = Told()
        let asked = Asked(answer: true)
        let decoder = try makeDecoder(live: LiveTuning(), told: told, asked: asked)
        defer { decoder.close() }
        try feedUntilAPicture(decoder)
        try #require(decoder.route == .videoToolboxZeroCopy, "the decoder left the hardware by itself")
        try #require(told.entries.isEmpty)

        try withBrokenPacket { packet in
            try decoder.decode(packet, emit: { _ in })
        }
        let invalidData = swift_AVERROR_INVALIDDATA()
        #expect(told.entries == ["fell back \(invalidData)"], "told \(told.entries)")
        #expect(decoder.route == .softwareCopy)
        #expect(asked.count == 0, "a failure in the middle of a stream is no start: nothing to ask the budget")
        #expect(decoder.needsRejoin)
    }

    @Test("A film's decoder is never retried and never asked to join again: the fallback it always made",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testAFilmsDecoderIsNotRetried() throws {
        let told = Told()
        let asked = Asked(answer: true)
        let decoder = try makeDecoder(live: nil, told: told, asked: asked)
        defer { decoder.close() }
        try #require(decoder.route == .videoToolboxZeroCopy)

        #expect(try decoder.recoverFromHardwareFailure(code: sentinel))
        #expect(told.entries == ["fell back \(sentinel)"], "told \(told.entries)")
        #expect(decoder.route == .softwareCopy)
        #expect(asked.count == 0)
        #expect(!decoder.needsRejoin, "a film is fed on, from where it was")
    }

    // MARK: - The pipeline

    /// A channel entered two pictures before a keyframe, the slices of some keyframes damaged
    /// (counted from the one the join can start on), with when each keyframe is shown.
    private struct Channel {
        let file: URL
        let keyframeSeconds: [Double]
        /// The number of video packets before each keyframe, in order.
        let packetsBeforeKeyframe: [Int]
    }

    private func makeChannel(breakingSlicesOfKeyframes broken: [Int]) throws -> Channel {
        var stream = try TransportStreamFixture.load().joined(picturesBeforeKeyframe: 2).stream
        let video = stream.pesStarts(pid: TransportStreamFixture.videoPID)
        let keyframeIndices = video.indices.filter { video[$0].isKeyframe }
        for ordinal in broken { try stream.breakVideoSlice(inPES: keyframeIndices[ordinal]) }
        return Channel(
            file: try stream.write(),
            keyframeSeconds: try keyframeIndices.map { try stream.presentationSeconds(ofPESStartingIn: video[$0].packet) },
            packetsBeforeKeyframe: keyframeIndices
        )
    }

    private func isRetried(_ event: LiveEvent) -> Bool {
        if case .hardwareRetried = event { return true }
        return false
    }

    private func isFellBack(_ event: LiveEvent) -> Bool {
        if case .decoderFellBackToCPU = event { return true }
        return false
    }

    private let hostStart: UInt64 = 1_000_000_000_000

    @Test("Through the pipeline: a hardware decode that fails on the first keyframe is retried once, said, and the join starts again at the next keyframe",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testThePipelineRetriesTheHardwareOnceAndJoinsAgain() throws {
        let channel = try makeChannel(breakingSlicesOfKeyframes: [0])
        defer { try? FileManager.default.removeItem(at: channel.file) }
        let tuning = LiveTuning()
        let rig = StartRig(live: tuning, allowHardware: true)
        let probed = try SourceProbe.open(url: channel.file, live: tuning)
        try rig.pipeline.load(probed: probed)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 6)

        let invalidData = swift_AVERROR_INVALIDDATA()
        #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
        #expect(rig.events.events.filter(isRetried) == [.hardwareRetried(code: invalidData)], "\(rig.events.events)")
        #expect(rig.events.events.filter(isFellBack).isEmpty, "the hardware was given up on at the first failure")
        #expect(rig.pipeline.routeDescription.contains("videotoolbox"), "\(rig.pipeline.routeDescription)")
        // The first picture is the second keyframe's; the first keyframe was given to the decoder and
        // is not a skipped packet, everything else before the second is.
        let first = try #require(rig.firstPictureSeconds)
        #expect(abs(first - channel.keyframeSeconds[1]) < 0.001, "the first picture is at \(first)")
        #expect(rig.pipeline.skippedPackets.video == channel.packetsBeforeKeyframe[1] - 1)
    }

    @Test("Through the pipeline: the second failure is the fallback to the CPU, and the join starts again once more",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testThePipelineFallsBackAfterTheRetryFails() throws {
        let channel = try makeChannel(breakingSlicesOfKeyframes: [0, 1])
        defer { try? FileManager.default.removeItem(at: channel.file) }
        let tuning = LiveTuning()
        let rig = StartRig(live: tuning, allowHardware: true)
        let probed = try SourceProbe.open(url: channel.file, live: tuning)
        try rig.pipeline.load(probed: probed)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 6)

        let invalidData = swift_AVERROR_INVALIDDATA()
        #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
        let said = rig.events.events.filter { isRetried($0) || isFellBack($0) }
        #expect(said == [.hardwareRetried(code: invalidData), .decoderFellBackToCPU(code: invalidData)], "\(rig.events.events)")
        #expect(!rig.pipeline.routeDescription.contains("videotoolbox"), "\(rig.pipeline.routeDescription)")
        let first = try #require(rig.firstPictureSeconds)
        #expect(abs(first - channel.keyframeSeconds[2]) < 0.001, "the first picture is at \(first)")
        #expect(rig.pipeline.skippedPackets.video == channel.packetsBeforeKeyframe[2] - 2)
    }

    @Test("Through the pipeline: the budget decides - the same failure 1 s into a 6 s budget is retried, 4 s into it is not",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testThePipelineAsksTheBudgetBeforeTheRetry() throws {
        let channel = try makeChannel(breakingSlicesOfKeyframes: [0])
        defer { try? FileManager.default.removeItem(at: channel.file) }

        func start(secondsIntoTheBudget seconds: UInt64) throws -> [LiveEvent] {
            let tuning = LiveTuning(startBudgetMilliseconds: 6000)
            // The clock stands still at that moment: the deadline is 5 s after the host's start, a
            // retry needs 1.5 s before it.
            let clock = TickingClock(start: hostStart + seconds * 1_000_000_000, stepMilliseconds: 0)
            let rig = StartRig(live: tuning, clock: clock, allowHardware: true)
            let probed = try SourceProbe.open(url: channel.file, live: tuning)
            try rig.pipeline.load(probed: probed, loadStartedAt: hostStart)
            defer { rig.pipeline.stop() }
            rig.playOn(rounds: 6)
            #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
            return rig.events.events.filter { isRetried($0) || isFellBack($0) }
        }
        let invalidData = swift_AVERROR_INVALIDDATA()
        #expect(try start(secondsIntoTheBudget: 1) == [.hardwareRetried(code: invalidData)])
        // 4 s + 1.5 s is after the deadline at 5 s: the failure goes on as it always did.
        #expect(try start(secondsIntoTheBudget: 4) == [.decoderFellBackToCPU(code: invalidData)])
    }

    @Test("A failure after the first picture starts the join again, for a live source: the CPU decoder is fed from a keyframe on",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testTheJoinStartsAgainAfterAFallback() throws {
        let rig = StartRig(live: LiveTuning(), allowHardware: true)
        try rig.pipeline.load(url: try fixture("h264_aac.mkv"))
        defer { rig.pipeline.stop() }
        rig.pipeline.waitForFeedQueue()
        try #require(rig.pipeline.routeDescription.contains("videotoolbox"))
        #expect(!rig.pipeline.joiningVideoForTesting, "the join ended at the first keyframe")

        try withBrokenPacket { packet in
            let delivered = try rig.pipeline.decodeVideoPacketForTesting(packet)
            #expect(delivered, "the pipeline has no video decoder")
        }
        #expect(rig.events.events.filter(isFellBack) == [.decoderFellBackToCPU(code: swift_AVERROR_INVALIDDATA())])
        #expect(rig.events.events.filter(isRetried).isEmpty, "a picture had come out: no retry")
        #expect(rig.pipeline.joiningVideoForTesting, "the new decoder must start at a keyframe")
    }

    @Test("A film's pipeline falls back as it always did and does not join again",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testAFilmsPipelineDoesNotJoinAgain() throws {
        let rig = StartRig(live: nil, allowHardware: true)
        try rig.pipeline.load(url: try fixture("h264_aac.mkv"))
        defer { rig.pipeline.stop() }
        rig.pipeline.waitForFeedQueue()
        try #require(rig.pipeline.routeDescription.contains("videotoolbox"))

        try withBrokenPacket { packet in
            let delivered = try rig.pipeline.decodeVideoPacketForTesting(packet)
            #expect(delivered, "the pipeline has no video decoder")
        }
        #expect(!rig.pipeline.routeDescription.contains("videotoolbox"), "the film's decoder did not fall back")
        #expect(!rig.pipeline.joiningVideoForTesting, "a film has no join")
        #expect(rig.events.events.isEmpty, "a film was told \(rig.events.events)")
    }
}
