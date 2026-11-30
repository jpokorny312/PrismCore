import Testing
import Foundation
import CoreMedia
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// B1.3, the route by the stream's own **sequence parameter set**: an H.264 stream whose SPS says
/// its pictures are coded as fields (`frame_mbs_only_flag` 0) is decoded on the CPU, with the
/// live slice threads and the deinterlacer, and VideoToolbox is not tried at all - Apple's
/// hardware decoder refuses such a stream, and libavcodec then falls back to software without a
/// word, after the start has paid for the attempt.
///
/// The SPS is read where it is first available: the decoder's extradata (a file's `avcC`, or what
/// a transport stream's probe extracted), else the first access unit the decoder is given, before
/// it decodes anything. One function decides it for both (`routeByParameterSets`).
///
/// Every expectation about the stream (its size, whether it is interlaced) comes from libavcodec
/// reading the same bytes in the test (`readFirstFrame`); the one about the hardware comes from
/// whether this machine opens H.264 on VideoToolbox at all (`VideoToolboxAvailability`).
@Suite("Live start route by parameter sets", .serialized)
struct LiveStartSPSRouteTests {

    // MARK: - Helpers

    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func record(_ entry: String) { lock.withLock { stored.append(entry) } }
        var entries: [String] { lock.withLock { stored } }
    }

    private func isRouted(_ event: LiveEvent) -> Bool {
        if case .routedByParameterSets = event { return true }
        return false
    }

    private func isRefused(_ event: LiveEvent) -> Bool {
        if case .hardwareRefused = event { return true }
        return false
    }

    private func isFellBack(_ event: LiveEvent) -> Bool {
        if case .decoderFellBackToCPU = event { return true }
        return false
    }

    private func isRetried(_ event: LiveEvent) -> Bool {
        if case .hardwareRetried = event { return true }
        return false
    }

    /// A packet no H.264 decoder can use - 64 bytes of 0xFF - the way a decode is made to fail.
    private func withBrokenPacket(_ body: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let allocated = try #require(packet)
        try FFmpegError.check(av_new_packet(allocated, 64), "av_new_packet")
        memset(allocated.pointee.data, 0xFF, 64)
        try body(allocated)
    }

    // MARK: - The decoder

    @Test("A decoder told its stream is coded as fields leaves the hardware before its first decode: the CPU, slice threads, the deinterlacer, and nothing to refuse")
    func testTheDecoderLeavesTheHardwareForAFieldCodedStream() throws {
        let told = Told()
        let decoder = try makeFixtureDecoder(
            "h264_interlaced.mkv", allowHardware: true, live: LiveTuning(),
            onHardwareFallback: { told.record("fell back \($0)") },
            onHardwareRetry: { told.record("retried \($0)") },
            onHardwareRefused: { told.record("refused \($0)") }
        )
        defer { decoder.close() }
        let wasOnTheHardware = decoder.route == .videoToolboxZeroCopy

        #expect(try decoder.routeForInterlacedCoding() == wasOnTheHardware, "the answer is whether the hardware was taken away")
        #expect(decoder.route == .softwareCopy)
        #expect(decoder.wantsDeinterlace)
        let settings = try #require(decoder.contextSettings)
        #expect(settings.activeThreadType & FF_THREAD_SLICE != 0, "the CPU context has no slice threads: \(settings)")
        #expect(decoder.routeDescription.contains("libavcodec"), "\(decoder.routeDescription)")
        #expect(!decoder.needsRejoin, "nothing was fed yet: nothing is lost, nothing to join again")

        let pictures = try feedFixture("h264_interlaced.mkv", to: decoder, untilPictures: 4)
        #expect(pictures >= 1, "the stream makes no picture on the CPU route")
        #expect(told.entries.isEmpty, "a decoder that is not on the hardware said \(told.entries)")
        #expect(decoder.firstPicture != nil)
    }

    @Test("A decoder that was never on the hardware only gets the deinterlacer, and says that it took nothing away")
    func testADecoderOnTheCPUOnlyGetsTheDeinterlacer() throws {
        let decoder = try makeFixtureDecoder("h264_interlaced.mkv", allowHardware: false, live: LiveTuning())
        defer { decoder.close() }
        try #require(decoder.route == .softwareCopy)
        let before = try #require(decoder.contextSettings)

        #expect(try decoder.routeForInterlacedCoding() == false)
        #expect(decoder.wantsDeinterlace)
        #expect(decoder.route == .softwareCopy)
        // The context was not opened again: there was nothing to take away.
        #expect(decoder.contextSettings?.threadCount == before.threadCount)
    }

    @Test("A film's decoder is never routed: it stays on the hardware it opened with, and no deinterlacer is turned on",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testAFilmsDecoderIsNeverRouted() throws {
        let decoder = try makeFixtureDecoder("h264_interlaced.mkv", allowHardware: true, live: nil)
        defer { decoder.close() }
        try #require(decoder.route == .videoToolboxZeroCopy)
        let deinterlacing = decoder.wantsDeinterlace

        #expect(try decoder.routeForInterlacedCoding() == false)
        #expect(decoder.route == .videoToolboxZeroCopy, "a film's decoder was taken off the hardware")
        #expect(decoder.wantsDeinterlace == deinterlacing)
    }

    @Test("After the route the hardware is not tried again: a failing packet is an error, with no retry and no fall back to be told")
    func testNothingIsRetriedAfterTheRoute() throws {
        let told = Told()
        let decoder = try makeFixtureDecoder(
            "h264_interlaced.mkv", allowHardware: true, live: LiveTuning(),
            onHardwareFallback: { told.record("fell back \($0)") },
            onHardwareRetry: { told.record("retried \($0)") }
        )
        defer { decoder.close() }
        try decoder.routeForInterlacedCoding()

        #expect(try decoder.recoverFromHardwareFailure(code: -5) == false, "the decoder is not on the hardware: nothing to recover from")
        try withBrokenPacket { packet in
            do {
                try decoder.decode(packet, emit: { _ in })
                Issue.record("a packet of 0xFF was taken by the CPU decoder")
            } catch let error as FFmpegError {
                #expect(error.code == swift_AVERROR_INVALIDDATA())
            }
        }
        #expect(told.entries.isEmpty, "told \(told.entries)")
        #expect(!decoder.needsRejoin)
    }

    // MARK: - The pipeline

    @Test("Through the pipeline: a stream whose extradata says fields is routed before its first packet, and the event follows the first access unit and comes before the first picture")
    func testAFieldCodedStreamIsRoutedByItsExtradata() throws {
        let url = try bundledFixture("h264_interlaced.mkv")
        let reading = try readFirstFrame(of: url)
        // The precondition that makes the comparison say something: libavcodec flags this stream's
        // pictures as interlaced, so it is one the route is about.
        try #require(reading.interlaced)

        let rig = StartRig(live: LiveTuning(), allowHardware: true)
        try rig.pipeline.load(url: url)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 6)
        try #require(!rig.video.enqueued.isEmpty, "no picture was played")

        #expect(rig.events.events.filter(isRouted) == [.routedByParameterSets(
            interlacedCoding: true, hardwareOff: VideoToolboxAvailability.h264, width: reading.width, height: reading.height
        )], "\(rig.events.events)")
        let order = rig.events.moments.filter {
            $0 == .blankedFirstAccessUnit || $0 == .blankedRoutedByParameterSets || $0 == .firstPictureDecoded
        }
        #expect(order == [.blankedFirstAccessUnit, .blankedRoutedByParameterSets, .firstPictureDecoded], "\(order)")

        // The route itself: the CPU with its slice threads, never refused, never retried, never fallen back.
        let description = rig.pipeline.routeDescription
        #expect(description.contains("libavcodec"), "\(description)")
        #expect(description.contains("slice threads"), "\(description)")
        #expect(rig.events.events.filter(isRefused).isEmpty, "\(rig.events.events)")
        #expect(rig.events.events.filter(isRetried).isEmpty)
        #expect(rig.events.events.filter(isFellBack).isEmpty)
    }

    @Test("Through the pipeline: a progressive stream says it is, with its size, and stays on the hardware it opened with",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testAProgressiveStreamStaysOnTheHardware() throws {
        let url = try bundledFixture("h264_aac.mkv")
        let reading = try readFirstFrame(of: url)
        try #require(!reading.interlaced)

        let rig = StartRig(live: LiveTuning(), allowHardware: true)
        try rig.pipeline.load(url: url)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 6)
        try #require(!rig.video.enqueued.isEmpty)

        #expect(rig.events.events.filter(isRouted) == [.routedByParameterSets(
            interlacedCoding: false, hardwareOff: false, width: reading.width, height: reading.height
        )], "\(rig.events.events)")
        #expect(rig.pipeline.routeDescription.contains("videotoolbox"), "\(rig.pipeline.routeDescription)")
        #expect(rig.events.events.filter(isRefused).isEmpty)
    }

    @Test("Through the pipeline: the SPS in the keyframe the join starts on routes a stream whose probe found no parameter sets")
    func testTheSPSOfTheJoinKeyframeIsRead() async throws {
        // Entered two pictures before a keyframe whose SPS and PPS are gone; the next keyframe has them,
        // and the probe (half a second of analysis) ended before it, so the decoder has no extradata.
        let cut = try TransportStreamFixture.load().joined(picturesBeforeKeyframe: 2)
        let stream = try cut.stream.withoutParameterSets(inKeyframes: [0])
        // The independent reading of the stream's size and coding is libavcodec's, off a file; the
        // pipeline gets the same bytes the way a channel comes: through a relay, which cannot be rewound.
        let file = try stream.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let reading = try readFirstFrame(of: file)
        let relay = try await StreamRelay.start(serving: stream)
        defer { relay.stop() }

        let tuning = LiveTuning()
        let source = try await SourceProbe.openDetached(url: relay.url, live: tuning)
        let extradataSize = try withExtendedLifetime(source) { () -> Int in
            let context = try #require(source.peekContextForTesting())
            try #require(context.pointee.pb.pointee.seekable == 0, "the relay's input must not be seekable")
            let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
            let stream = try #require(context.pointee.streams[Int(index)])
            return Int(stream.pointee.codecpar.pointee.extradata_size)
        }
        // The precondition: the SPS can only have come from the packet.
        try #require(extradataSize == 0, "the probe found the parameter sets: the extradata would route this stream")

        let rig = StartRig(live: tuning)
        try rig.pipeline.load(probed: source)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 6)
        try #require(!rig.video.enqueued.isEmpty, "\(String(describing: rig.pipeline.failureError))")

        #expect(rig.events.events.filter(isRouted) == [.routedByParameterSets(
            interlacedCoding: false, hardwareOff: false, width: reading.width, height: reading.height
        )], "\(rig.events.events)")
        let order = rig.events.moments.filter {
            $0 == .firstStartablePacket || $0 == .blankedFirstAccessUnit || $0 == .blankedRoutedByParameterSets || $0 == .firstPictureDecoded
        }
        #expect(order == [.firstStartablePacket, .blankedFirstAccessUnit, .blankedRoutedByParameterSets, .firstPictureDecoded], "\(order)")
    }

    @Test("Through the pipeline: a codec with no SPS to read decides nothing - no event, the route it always had")
    func testACodecWithNoH264SPSIsNotRouted() throws {
        for name in ["vp9.webm", "hevc_eac3.mkv"] {
            let rig = StartRig(live: LiveTuning(), allowHardware: true)
            try rig.pipeline.load(url: try bundledFixture(name))
            defer { rig.pipeline.stop() }
            rig.playOn(rounds: 4)
            try #require(!rig.video.enqueued.isEmpty, "\(name) played no picture")
            #expect(rig.events.events.filter(isRouted).isEmpty, "\(name): \(rig.events.events)")
        }
    }

    @Test("A film is never routed: the same interlaced stream, loaded as a film, says nothing and keeps the route it opened with")
    func testAFilmIsNeverRoutedByItsParameterSets() throws {
        let rig = StartRig(live: nil, allowHardware: true)
        try rig.pipeline.load(url: try bundledFixture("h264_interlaced.mkv"))
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 4)
        #expect(rig.events.events.isEmpty, "a film was told \(rig.events.events)")
        // The live suffix of the route is the tuning's: a film has none.
        #expect(!rig.pipeline.routeDescription.contains("slice threads"), "\(rig.pipeline.routeDescription)")
    }

    @Test("After the route the join rule still holds: a decoder reopened for the CPU by the SPS asks for no rejoin, and a later failure rejoins as it always did")
    func testTheJoinRuleHoldsAfterTheRoute() throws {
        let rig = StartRig(live: LiveTuning(), allowHardware: true)
        try rig.pipeline.load(url: try bundledFixture("h264_interlaced.mkv"))
        defer { rig.pipeline.stop() }
        rig.pipeline.waitForFeedQueue()
        try #require(rig.pipeline.routeDescription.contains("libavcodec"), "the stream was not routed to the CPU")
        #expect(!rig.pipeline.joiningVideoForTesting, "the join ended at the first keyframe, on the CPU decoder the route opened")
        #expect(rig.pipeline.skippedPackets.video == 0)

        // A failure on the CPU is an error, as it always was: it is not a hardware failure, and the
        // pipeline does not start a join for it.
        try withBrokenPacket { packet in
            do {
                _ = try rig.pipeline.decodeVideoPacketForTesting(packet)
                Issue.record("the CPU decoder took a packet of 0xFF")
            } catch let error as FFmpegError {
                #expect(error.code == swift_AVERROR_INVALIDDATA())
            }
        }
        #expect(!rig.pipeline.joiningVideoForTesting)
        #expect(rig.events.events.filter(isFellBack).isEmpty)
    }
}
