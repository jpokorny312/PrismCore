import Testing
import Foundation
import CoreMedia
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// What a live start says about **the route its video took** and **the first picture it got**:
///
/// - B0.2, the route's truth: libavcodec's `get_format` answers with the software format when
///   the hardware cannot be set up for a stream, without an error, so a decoder opened with
///   VideoToolbox that is decoding on the CPU reports no fall back and the host's log says
///   "videotoolbox" for a channel that is not on it. The first frame's pixel format shows it
///   (`SoftwareVideoDecoder.refusalName`, `LiveEvent.hardwareRefused`).
/// - E2, the first picture's fields and size (`LiveEvent.firstPictureFields`): measurements,
///   read off the decoded frame.
///
/// The expected values come from **a second reader of the same bytes** (`readFirstFrame`:
/// libavcodec called in the test) or from the header's own flag names, never from what the
/// fixtures are believed to hold.
@Suite("Live start route and first picture", .serialized)
struct LiveStartRouteTests {

    // MARK: - Helpers

    /// What a decoder told its owner, in order, as text.
    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func record(_ entry: String) { lock.withLock { stored.append(entry) } }
        var entries: [String] { lock.withLock { stored } }
    }

    /// A frame made by hand: only what `noteFirstPicture` reads is set.
    private func withFrame(
        format: AVPixelFormat, flags: Int32 = 0, width: Int32 = 320, height: Int32 = 240,
        _ body: (UnsafeMutablePointer<AVFrame>) throws -> Void
    ) throws {
        var frame = av_frame_alloc()
        defer { av_frame_free(&frame) }
        let allocated = try #require(frame)
        allocated.pointee.format = format.rawValue
        allocated.pointee.flags = flags
        allocated.pointee.width = width
        allocated.pointee.height = height
        try body(allocated)
    }

    private func isRefused(_ event: LiveEvent) -> Bool {
        if case .hardwareRefused = event { return true }
        return false
    }

    private func isFields(_ event: LiveEvent) -> Bool {
        if case .firstPictureFields = event { return true }
        return false
    }

    // MARK: - B0.2: the rule

    @Test("A decoder opened with the hardware whose first frame came in software refused it: the answer is the pixel format's name")
    func testARefusalIsNamedByThePixelFormatOfTheFirstFrame() {
        #expect(SoftwareVideoDecoder.refusalName(openedWithHardware: true, firstFrameFormat: AV_PIX_FMT_YUV420P) == "yuv420p")
        #expect(SoftwareVideoDecoder.refusalName(openedWithHardware: true, firstFrameFormat: AV_PIX_FMT_YUV420P10LE) == "yuv420p10le")
        #expect(SoftwareVideoDecoder.refusalName(openedWithHardware: true, firstFrameFormat: AV_PIX_FMT_NV12) == "nv12")
    }

    @Test("A frame that is VideoToolbox's is the route working, not a refusal")
    func testAHardwareFrameIsNoRefusal() {
        #expect(SoftwareVideoDecoder.refusalName(openedWithHardware: true, firstFrameFormat: AV_PIX_FMT_VIDEOTOOLBOX) == nil)
    }

    @Test("A decoder that never had the hardware refused nothing, whatever its frames are")
    func testADecoderOnTheCPUNeverRefusedAnything() {
        #expect(SoftwareVideoDecoder.refusalName(openedWithHardware: false, firstFrameFormat: AV_PIX_FMT_YUV420P) == nil)
        #expect(SoftwareVideoDecoder.refusalName(openedWithHardware: false, firstFrameFormat: AV_PIX_FMT_VIDEOTOOLBOX) == nil)
    }

    @Test("A pixel format libavutil has no name for is called unknown, and the refusal is still told")
    func testAFormatWithNoNameIsStillARefusal() {
        #expect(SoftwareVideoDecoder.refusalName(openedWithHardware: true, firstFrameFormat: AV_PIX_FMT_NONE) == "unknown")
        #expect(SoftwareVideoDecoder.refusalName(openedWithHardware: true, firstFrameFormat: AVPixelFormat(rawValue: 100_000)) == "unknown")
    }

    // MARK: - B0.2: the decoder

    @Test("A decoder opened with the hardware that gets a software first frame tells it once, with the format's name; the second frame tells nothing",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testTheFirstSoftwareFrameOfAHardwareDecoderIsToldOnce() throws {
        let told = Told()
        let decoder = try makeFixtureDecoder(
            "h264_aac.mkv", allowHardware: true, live: LiveTuning(), onHardwareRefused: { told.record($0) }
        )
        defer { decoder.close() }
        try #require(decoder.route == .videoToolboxZeroCopy, "the decoder was not opened with the hardware")

        try withFrame(format: AV_PIX_FMT_YUV420P) { frame in
            decoder.noteFirstPicture(frame)
            #expect(told.entries == ["yuv420p"], "told \(told.entries)")
            decoder.noteFirstPicture(frame)
            #expect(told.entries == ["yuv420p"], "the refusal was told again: \(told.entries)")
        }
    }

    @Test("A decoder opened with the hardware whose first frame is VideoToolbox's tells nothing, and a later software frame is not the first",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testAHardwareFirstFrameTellsNothingAndOnlyTheFirstFrameCounts() throws {
        let told = Told()
        let decoder = try makeFixtureDecoder(
            "h264_aac.mkv", allowHardware: true, live: LiveTuning(), onHardwareRefused: { told.record($0) }
        )
        defer { decoder.close() }
        try #require(decoder.route == .videoToolboxZeroCopy)

        try withFrame(format: AV_PIX_FMT_VIDEOTOOLBOX) { frame in decoder.noteFirstPicture(frame) }
        #expect(told.entries.isEmpty, "a hardware frame was called a refusal: \(told.entries)")
        // The first frame is the one that is looked at: a software frame after it is a change inside
        // the stream (the route corrects itself, `pixelBuffer(for:)`), not the refusal of a start.
        try withFrame(format: AV_PIX_FMT_YUV420P) { frame in decoder.noteFirstPicture(frame) }
        #expect(told.entries.isEmpty, "a later frame was taken for the first: \(told.entries)")
    }

    @Test("A decoder on the CPU - asked for, or a film's - tells nothing about its first frame, and a film keeps no facts of it")
    func testADecoderThatIsNotLiveOrNotOnTheHardwareTellsNothing() throws {
        let told = Told()
        let cpu = try makeFixtureDecoder(
            "h264_aac.mkv", allowHardware: false, live: LiveTuning(), onHardwareRefused: { told.record($0) }
        )
        defer { cpu.close() }
        try withFrame(format: AV_PIX_FMT_YUV420P) { frame in cpu.noteFirstPicture(frame) }
        #expect(told.entries.isEmpty, "a decoder that never had the hardware refused it: \(told.entries)")
        #expect(cpu.firstPicture != nil, "a live decoder keeps what its first picture says")

        // A film's decoder is given no closure by its pipeline, and reads nothing off its frames;
        // even if it were given one, it is not told (`live == nil`).
        let film = try makeFixtureDecoder(
            "h264_aac.mkv", allowHardware: true, live: nil, onHardwareRefused: { told.record($0) }
        )
        defer { film.close() }
        try withFrame(format: AV_PIX_FMT_YUV420P) { frame in film.noteFirstPicture(frame) }
        #expect(told.entries.isEmpty, "a film's decoder was asked about its route: \(told.entries)")
        #expect(film.firstPicture == nil, "a film keeps no facts of its first picture")
    }

    @Test("A real decode on the hardware that VideoToolbox accepts reports no refusal and stays on the hardware",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testARealHardwareDecodeIsNotCalledARefusal() throws {
        let told = Told()
        let decoder = try makeFixtureDecoder(
            "h264_aac.mkv", allowHardware: true, live: LiveTuning(), onHardwareRefused: { told.record($0) }
        )
        defer { decoder.close() }
        try #require(decoder.route == .videoToolboxZeroCopy)
        let pictures = try feedFixture("h264_aac.mkv", to: decoder, untilPictures: 3)
        try #require(pictures >= 1, "the decoder made no picture")
        // The precondition that makes "nothing was told" mean something: the pictures were the hardware's.
        try #require(decoder.route == .videoToolboxZeroCopy, "VideoToolbox did not decode the fixture")
        #expect(told.entries.isEmpty, "\(told.entries)")
    }

    @Test("A real decode of an interlaced-coded stream: when VideoToolbox refuses it, that is told once, before the first picture, with the format libavcodec itself decodes it in",
          .enabled(if: VideoToolboxAvailability.h264, "needs a VideoToolbox decoder for H.264"))
    func testARealRefusalIsToldBeforeTheFirstPicture() throws {
        let reading = try readFirstFrame(of: try bundledFixture("h264_interlaced.mkv"))
        let log = Told()
        let decoder = try makeFixtureDecoder(
            "h264_interlaced.mkv", allowHardware: true, live: LiveTuning(), onHardwareRefused: { log.record("refused \($0)") }
        )
        defer { decoder.close() }
        try #require(decoder.route == .videoToolboxZeroCopy, "the decoder was not opened with the hardware")
        let pictures = try feedFixture("h264_interlaced.mkv", to: decoder, untilPictures: 3, onPicture: { log.record("picture") })
        try #require(pictures >= 1, "the decoder made no picture")
        // The precondition that makes the rest say something: the first picture came in software (the
        // route is corrected from the first frame's format), so there was a refusal to tell.
        try #require(decoder.route == .softwareCopy, "VideoToolbox decoded the interlaced fixture: nothing was refused here")

        #expect(log.entries.first == "refused \(reading.pixelFormatName)", "told \(log.entries)")
        #expect(log.entries.filter { $0.hasPrefix("refused") }.count == 1, "told \(log.entries)")
        #expect(log.entries.filter { $0 == "picture" }.count == pictures)
    }

    // MARK: - B0.2: the pipeline

    @Test("The decoder's reports become the pipeline's events - a refusal, a retry, a fall back - and a film has no closures at all")
    func testTheDecoderCallbacksBecomeTheEventsOfAStart() throws {
        let rig = StartRig(live: LiveTuning())
        let callbacks = try #require(rig.pipeline.liveDecoderCallbacksForTesting)
        callbacks.refusedHardware("yuv420p")
        callbacks.retriedHardware(-5)
        callbacks.fellBackToCPU(-6)
        #expect(rig.events.events == [
            .hardwareRefused(pixelFormat: "yuv420p"), .hardwareRetried(code: -5), .decoderFellBackToCPU(code: -6),
        ], "\(rig.events.events)")

        let film = StartRig(live: nil)
        #expect(film.pipeline.liveDecoderCallbacksForTesting == nil, "a film's decoder was given closures")
        #expect(film.events.events.isEmpty)
    }

    @Test("The retry closure asks the start budget, counted from the host's start of the load: with no budget it says yes, with one it says yes early and no late")
    func testTheRetryClosureAsksTheBudget() throws {
        let hostStart: UInt64 = 1_000_000_000_000
        /// The closure of a pipeline that has loaded and has **no picture** (a source with no video: no
        /// picture will come, which is the state a retry is asked in), on a clock that stands `secondsIn`
        /// after the host's start of the load.
        func ask(budgetMilliseconds: Int, secondsIn: UInt64, file: String = "audio_only_multi.mka") throws -> (answer: Bool, pictureOut: Bool) {
            let tuning = LiveTuning(startBudgetMilliseconds: budgetMilliseconds)
            let clock = TickingClock(start: hostStart + secondsIn * 1_000_000_000, stepMilliseconds: 0)
            let rig = StartRig(live: tuning, clock: clock)
            let probed = try SourceProbe.open(url: try bundledFixture(file), live: tuning)
            try rig.pipeline.load(probed: probed, loadStartedAt: hostStart)
            defer { rig.pipeline.stop() }
            let callbacks = try #require(rig.pipeline.liveDecoderCallbacksForTesting)
            return (callbacks.mayRetryHardware(), rig.events.events.contains(.firstPictureDecoded))
        }
        func mayRetry(budgetMilliseconds: Int, secondsIn: UInt64) throws -> Bool {
            let asked = try ask(budgetMilliseconds: budgetMilliseconds, secondsIn: secondsIn)
            try #require(!asked.pictureOut, "a picture came: the deadline no longer bounds anything")
            return asked.answer
        }
        // The deadline is the budget less a second after the host's start; a retry needs 1.5 s before it.
        #expect(try mayRetry(budgetMilliseconds: 6000, secondsIn: 1), "1 s in: the retry fits")
        #expect(try mayRetry(budgetMilliseconds: 6000, secondsIn: 3), "3 s in: 4.5 s is before the deadline at 5 s")
        #expect(try !mayRetry(budgetMilliseconds: 6000, secondsIn: 4), "4 s in: 5.5 s is after the deadline at 5 s")
        #expect(try !mayRetry(budgetMilliseconds: 6000, secondsIn: 5), "5 s in: at the deadline")
        #expect(try mayRetry(budgetMilliseconds: 0, secondsIn: 100), "no budget: no deadline, the retry is allowed")
        // The deadline bounds a start and nothing after it: once a picture is out the decoder is not asking
        // (a failure after the first picture is the fallback), and the closure answers yes whatever the time.
        let afterAPicture = try ask(budgetMilliseconds: 6000, secondsIn: 100, file: "h264_aac.mkv")
        try #require(afterAPicture.pictureOut, "the fixture made no picture while loading")
        #expect(afterAPicture.answer, "a picture is out: no deadline")
    }

    // MARK: - E2: the mapping

    @Test("The flags libavcodec puts on a frame become the event: interlaced and top field first are two separate bits")
    func testTheFlagsOfAFrameBecomeTheFirstPictureFields() {
        func event(_ flags: Int32, _ width: Int32 = 720, _ height: Int32 = 576) -> LiveEvent {
            SoftwareVideoDecoder.pictureFacts(flags: flags, width: width, height: height).event
        }
        #expect(event(0) == .firstPictureFields(interlaced: false, topFieldFirst: false, width: 720, height: 576))
        #expect(event(AV_FRAME_FLAG_INTERLACED) == .firstPictureFields(interlaced: true, topFieldFirst: false, width: 720, height: 576))
        #expect(event(AV_FRAME_FLAG_TOP_FIELD_FIRST) == .firstPictureFields(interlaced: false, topFieldFirst: true, width: 720, height: 576))
        #expect(
            event(AV_FRAME_FLAG_INTERLACED | AV_FRAME_FLAG_TOP_FIELD_FIRST)
                == .firstPictureFields(interlaced: true, topFieldFirst: true, width: 720, height: 576)
        )
    }

    @Test("The other flags of a frame - key, corrupt, discard, lossless - say nothing about its fields; the size is the frame's, as it is")
    func testTheOtherFlagsAndTheSizeAreCarriedThroughAsTheyAre() {
        let others = AV_FRAME_FLAG_KEY | AV_FRAME_FLAG_CORRUPT | AV_FRAME_FLAG_DISCARD | AV_FRAME_FLAG_LOSSLESS
        #expect(
            SoftwareVideoDecoder.pictureFacts(flags: others, width: 1920, height: 1080).event
                == .firstPictureFields(interlaced: false, topFieldFirst: false, width: 1920, height: 1080)
        )
        #expect(
            SoftwareVideoDecoder.pictureFacts(flags: others | AV_FRAME_FLAG_INTERLACED, width: 704, height: 480).event
                == .firstPictureFields(interlaced: true, topFieldFirst: false, width: 704, height: 480)
        )
    }

    // MARK: - E2: the decoder reads the real thing

    @Test("The first picture of a progressive stream: not interlaced, and the size libavcodec itself reads off the same bytes")
    func testTheFirstPictureFactsOfAProgressiveStream() throws {
        let reading = try readFirstFrame(of: try bundledFixture("h264_aac.mkv"))
        try #require(!reading.interlaced, "the fixture is progressive")
        try #require(reading.width > 0 && reading.height > 0)

        let decoder = try makeFixtureDecoder("h264_aac.mkv", allowHardware: false, live: LiveTuning())
        defer { decoder.close() }
        try #require(decoder.firstPicture == nil, "nothing has come out of a decoder that was just opened")
        try #require(try feedFixture("h264_aac.mkv", to: decoder, untilPictures: 4) >= 1)
        #expect(decoder.firstPicture == SoftwareVideoDecoder.FirstPictureFacts(
            interlaced: reading.interlaced, topFieldFirst: reading.topFieldFirst,
            width: reading.width, height: reading.height
        ))
    }

    @Test("The first picture of an interlaced stream says interlaced, with the parity libavcodec itself reads off the same bytes")
    func testTheFirstPictureFactsOfAnInterlacedStream() throws {
        let reading = try readFirstFrame(of: try bundledFixture("h264_interlaced.mkv"))
        // The precondition that makes the comparison say something: a decoder that read no flag at
        // all would report "progressive", which differs from this stream.
        try #require(reading.interlaced, "the fixture is interlaced")

        let decoder = try makeFixtureDecoder("h264_interlaced.mkv", allowHardware: false, live: LiveTuning())
        defer { decoder.close() }
        try #require(try feedFixture("h264_interlaced.mkv", to: decoder, untilPictures: 4) >= 1)
        #expect(decoder.firstPicture == SoftwareVideoDecoder.FirstPictureFacts(
            interlaced: true, topFieldFirst: reading.topFieldFirst, width: reading.width, height: reading.height
        ))
        // The facts stay those of the first picture: more pictures do not replace them.
        let before = decoder.firstPicture
        try feedFixture("h264_interlaced.mkv", to: decoder, untilPictures: 8)
        #expect(decoder.firstPicture == before)
    }

    @Test("A film's decoder keeps no facts of its pictures and tells nobody anything")
    func testAFilmsDecoderKeepsNoFactsOfItsFirstPicture() throws {
        let told = Told()
        let decoder = try makeFixtureDecoder(
            "h264_aac.mkv", allowHardware: false, live: nil, onHardwareRefused: { told.record($0) }
        )
        defer { decoder.close() }
        try #require(try feedFixture("h264_aac.mkv", to: decoder, untilPictures: 3) >= 1)
        #expect(decoder.firstPicture == nil)
        #expect(told.entries.isEmpty)
    }

    // MARK: - E2: through the pipeline

    @Test("Through the pipeline: the first picture's fields are said once, right behind the first picture, and are what libavcodec reads off the same bytes")
    func testThePipelineSaysTheFirstPictureFieldsOnce() throws {
        for name in ["h264_aac.mkv", "h264_interlaced.mkv"] {
            let url = try bundledFixture(name)
            let reading = try readFirstFrame(of: url)
            let rig = StartRig(live: LiveTuning())
            try rig.pipeline.load(url: url)
            defer { rig.pipeline.stop() }
            rig.playOn(rounds: 4)
            try #require(!rig.video.enqueued.isEmpty, "\(name) played no picture")

            #expect(rig.events.events.filter(isFields) == [.firstPictureFields(
                interlaced: reading.interlaced, topFieldFirst: reading.topFieldFirst,
                width: reading.width, height: reading.height
            )], "\(name): \(rig.events.events)")
            // Behind the moment it is about, and once.
            let order = rig.events.moments.filter { $0 == .firstPictureDecoded || isFields($0) }
            #expect(order == [.firstPictureDecoded, .blankedFirstPictureFields], "\(name): \(order)")
        }
    }

    @Test("A film says nothing of its first picture: the same bytes, played as a film, tell no event")
    func testAFilmSaysNothingOfItsFirstPicture() throws {
        let rig = StartRig(live: nil)
        try rig.pipeline.load(url: try bundledFixture("h264_aac.mkv"))
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 4)
        try #require(!rig.video.enqueued.isEmpty, "the film played no picture")
        #expect(rig.events.events.isEmpty, "a film was told \(rig.events.events)")
    }

    @Test("A live pipeline on the CPU never says a refusal: it had no hardware to be refused by")
    func testAPipelineThatDidNotAskForTheHardwareSaysNoRefusal() throws {
        let rig = StartRig(live: LiveTuning(), allowHardware: false)
        try rig.pipeline.load(url: try bundledFixture("h264_interlaced.mkv"))
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 4)
        try #require(!rig.video.enqueued.isEmpty)
        #expect(rig.events.events.filter(isRefused).isEmpty, "\(rig.events.events)")
    }
}
