import Testing
import Foundation
import AVFoundation
import CoreMedia
@testable import PrismCore

/// What a live pipeline counts about its sound and its reader (`LiveCounters`,
/// `LiveCounterBook`, `LiveCounterGauge`): the behaviour on its own with the time and the
/// clock handed in, then what a pipeline makes of it on a stream - the corrupt packets of
/// a damaged transport stream, the reader held at the picture cap, the sound running dry.
/// Counting only: nothing in the pipeline depends on a number here.
@Suite("Live counters", .serialized)
struct LiveCounterTests {

    // MARK: - The book, on its own

    private let milliseconds: UInt64 = 1_000_000

    @Test("A gap is a buffer that starts behind the running clock after the sound has been in time; the run of late buffers at the start is not one")
    func testAGapIsTheSoundRunningDryAfterItWasInTime() {
        var book = LiveCounterBook()
        // The clock stands at 10 s. A start's first buffers are behind it (`audioLate`'s business) ...
        book.audioEnqueued(start: 9.900, end: 9.932, previousEnd: nil, clock: 10.0)
        book.audioEnqueued(start: 9.932, end: 9.964, previousEnd: 9.932, clock: 10.0)
        #expect(book.read(at: 0).audioGaps == 0, "the late run of a start is not a gap")
        // ... then the sound is in time ...
        book.audioEnqueued(start: 10.0, end: 10.032, previousEnd: 9.964, clock: 10.0)
        #expect(book.read(at: 0).audioGaps == 0)
        // ... and then the renderer runs dry: the clock has moved on, and two buffers start behind it.
        book.audioEnqueued(start: 10.032, end: 10.064, previousEnd: 10.032, clock: 10.5)
        book.audioEnqueued(start: 10.064, end: 10.096, previousEnd: 10.064, clock: 10.5)
        let counted = book.read(at: 0)
        #expect(counted.audioGaps == 1, "two buffers in a row are one gap")
        #expect(counted.audioGapMilliseconds == 64, "the two buffers that lay behind the clock: \(counted.audioGapMilliseconds) ms")
    }

    @Test("Gaps are told apart by the sound being in time between them, and only the part behind the clock is counted")
    func testGapsAreSeparatedByInTimeSoundAndCountOnlyWhatLayBehindTheClock() {
        var book = LiveCounterBook()
        book.audioEnqueued(start: 20.0, end: 20.5, previousEnd: nil, clock: 20.0)           // in time
        book.audioEnqueued(start: 20.5, end: 21.0, previousEnd: 20.5, clock: 20.75)         // half behind: 250 ms
        book.audioEnqueued(start: 21.0, end: 21.5, previousEnd: 21.0, clock: 21.0)          // in time again
        book.audioEnqueued(start: 21.5, end: 22.0, previousEnd: 21.5, clock: 30.0)          // far behind: all of it, 500 ms
        book.audioEnqueued(start: 22.0, end: 22.5, previousEnd: 22.0, clock: 30.0)          // and the next: same gap, 500 ms
        let counted = book.read(at: 0)
        #expect(counted.audioGaps == 2)
        #expect(counted.audioGapMilliseconds == 250 + 500 + 500)
        // The counter-proof: sound that is never in time never had a gap to count.
        var never = LiveCounterBook()
        never.audioEnqueued(start: 1.0, end: 1.5, previousEnd: nil, clock: 5.0)
        never.audioEnqueued(start: 1.5, end: 2.0, previousEnd: 1.5, clock: 5.0)
        #expect(never.read(at: 0).audioGaps == 0)
    }

    @Test("A jump is a buffer that starts more than 100 ms from the end of the one before, earlier or later; a first buffer is none")
    func testAJumpIsAStartMoreThan100MillisecondsFromThePreviousEnd() {
        var book = LiveCounterBook()
        book.audioEnqueued(start: 5.0, end: 5.5, previousEnd: nil, clock: nil)           // first of a run: none
        book.audioEnqueued(start: 5.5, end: 6.0, previousEnd: 5.5, clock: nil)           // continuous: none
        book.audioEnqueued(start: 6.0625, end: 6.5, previousEnd: 6.0, clock: nil)        // 62.5 ms later: none
        #expect(book.read(at: 0).audioJumps == 0)
        book.audioEnqueued(start: 6.625, end: 7.0, previousEnd: 6.5, clock: nil)         // 125 ms later: one
        book.audioEnqueued(start: 6.875, end: 7.25, previousEnd: 7.0, clock: nil)        // 125 ms earlier: two
        let counted = book.read(at: 0)
        #expect(counted.audioJumps == 2)
        #expect(counted.audioGaps == 0, "a jump is not a gap, and there is no clock")
    }

    @Test("Corrupt packets are counted per stream")
    func testCorruptPacketsAreCountedPerStream() {
        var book = LiveCounterBook()
        book.corruptPacket(video: true)
        book.corruptPacket(video: true)
        book.corruptPacket(video: true)
        book.corruptPacket(video: false)
        let counted = book.read(at: 0)
        #expect(counted.corruptVideoPackets == 3)
        #expect(counted.corruptAudioPackets == 1)
        // They are totals: a read does not start them over.
        #expect(book.read(at: 0).corruptVideoPackets == 3)
    }

    @Test("The lowest lead of the sound over the clock is kept for the window, and reading it starts the window over")
    func testTheLowestLeadIsKeptForTheWindowAndAReadStartsItOver() {
        var book = LiveCounterBook()
        // The first buffer of a run has nothing before it to measure.
        book.audioEnqueued(start: 10.0, end: 10.5, previousEnd: nil, clock: 9.0)
        #expect(book.read(at: 0).audioAheadMinMilliseconds == 0, "nothing measured is zero")

        book.audioEnqueued(start: 10.5, end: 11.0, previousEnd: 10.5, clock: 9.0)        // the sound ahead by 1.5 s
        book.audioEnqueued(start: 11.0, end: 11.5, previousEnd: 11.0, clock: 10.25)      // 0.75 s
        book.audioEnqueued(start: 11.5, end: 12.0, previousEnd: 11.5, clock: 10.0)       // 1.5 s again
        #expect(book.read(at: 0).audioAheadMinMilliseconds == 750, "the lowest point of the window")
        #expect(book.read(at: 0).audioAheadMinMilliseconds == 0, "the window starts over with every read")

        // The clock past the end of the sound: a negative lead.
        book.audioEnqueued(start: 12.0, end: 12.5, previousEnd: 12.0, clock: 13.0)
        #expect(book.read(at: 0).audioAheadMinMilliseconds == -1000)
        // No clock running: nothing to measure against.
        book.audioEnqueued(start: 12.5, end: 13.0, previousEnd: 12.5, clock: nil)
        #expect(book.read(at: 0).audioAheadMinMilliseconds == 0)
    }

    @Test("The reader held by the video cap and by the queue's bound are counted as separate episodes, with the time each lasted")
    func testHeldEpisodesAreCountedOnceEachWithTheirMilliseconds() {
        var book = LiveCounterBook()
        let second: UInt64 = 1_000 * milliseconds
        // An episode of the video cap: a second report of the same one is not a new episode.
        book.readerHeld(byVideoCap: true, byDeferredLimit: false, at: 1 * second)
        book.readerHeld(byVideoCap: true, byDeferredLimit: false, at: 1 * second + 200 * milliseconds)
        var counted = book.read(at: 1 * second + 500 * milliseconds)
        #expect(counted.heldByVideoCap == 1)
        #expect(counted.heldByVideoCapMilliseconds == 500, "an episode that is open counts up to the read")
        #expect(counted.deferredLimitHit == 0 && counted.deferredLimitHitMilliseconds == 0)

        // It ends: one second in all. Then a second episode, with the queue's bound as well.
        book.readerHeld(byVideoCap: false, byDeferredLimit: false, at: 2 * second)
        book.readerHeld(byVideoCap: true, byDeferredLimit: true, at: 3 * second)
        counted = book.read(at: 3 * second + 250 * milliseconds)
        #expect(counted.heldByVideoCap == 2)
        #expect(counted.heldByVideoCapMilliseconds == 1000 + 250)
        #expect(counted.deferredLimitHit == 1, "the bound has its own counter")
        #expect(counted.deferredLimitHitMilliseconds == 250)

        // The bound's episode ends while the cap's goes on.
        book.readerHeld(byVideoCap: true, byDeferredLimit: false, at: 3 * second + 500 * milliseconds)
        counted = book.read(at: 3 * second + 600 * milliseconds)
        #expect(counted.heldByVideoCap == 2, "the same episode of the cap")
        #expect(counted.heldByVideoCapMilliseconds == 1000 + 600)
        #expect(counted.deferredLimitHit == 1)
        #expect(counted.deferredLimitHitMilliseconds == 500)
    }

    /// The three numbers of the pictures set aside, in the order of `LiveCounters`.
    private func setAside(_ counted: LiveCounters) -> [Int] {
        [counted.deferredPackets, counted.deferredPeakKiB, counted.deferredPeakMilliseconds]
    }

    @Test("The pictures set aside: how many, and the most the queue held in KiB (rounded up) and in milliseconds, for a window that a read opens at the level the queue stands at")
    func testThePicturesSetAsideAreCountedWithThePeaksOfTheQueueForTheWindow() {
        var book = LiveCounterBook()
        // --- A window with nothing in it, and an empty queue: zeros.
        #expect(setAside(book.read(at: 0)) == [0, 0, 0])

        // --- Three packets are put at the back (1 byte; 1536; 3000 bytes in all, 80 ms of stream), then the
        // queue is decoded down to nothing: the window keeps the most it held, not where it ended.
        book.setAsideQueueChanged(bytes: 1, spanSeconds: 0, packetAdded: true)
        book.setAsideQueueChanged(bytes: 1536, spanSeconds: 0.04, packetAdded: true)
        book.setAsideQueueChanged(bytes: 3000, spanSeconds: 0.08, packetAdded: true)
        book.setAsideQueueChanged(bytes: 1500, spanSeconds: 0.04, packetAdded: false)
        book.setAsideQueueChanged(bytes: 0, spanSeconds: 0, packetAdded: false)
        #expect(setAside(book.read(at: 0)) == [3, 3, 80], "three packets; 3000 bytes are 3 KiB rounded up; 80 ms")
        // --- The queue stands empty where the window opened, and nothing was set aside: zeros again.
        #expect(setAside(book.read(at: 0)) == [0, 0, 0], "the packets are the window's, not a total")

        // --- One packet that is still in the queue at the read ...
        book.setAsideQueueChanged(bytes: 2500, spanSeconds: 0.1, packetAdded: true)
        #expect(setAside(book.read(at: 0)) == [1, 3, 100])
        // ... shows its level in every window after it, with nothing set aside in them.
        #expect(setAside(book.read(at: 0)) == [0, 3, 100], "a queue that keeps holding shows its level")
        #expect(setAside(book.read(at: 0)) == [0, 3, 100])

        // --- The queue falls to exactly 1 KiB: the window it falls in has its start level as the peak, the
        // next one opens at the new level, and 1024 bytes are 1 KiB, not 2.
        book.setAsideQueueChanged(bytes: 1024, spanSeconds: 0.02, packetAdded: false)
        #expect(setAside(book.read(at: 0)) == [0, 3, 100])
        #expect(setAside(book.read(at: 0)) == [0, 1, 20], "1024 bytes are 1 KiB")
        // One byte more is 2.
        book.setAsideQueueChanged(bytes: 1025, spanSeconds: 0.03, packetAdded: true)
        #expect(setAside(book.read(at: 0)) == [1, 2, 30])

        // --- A release (a flush, a seek, the stop): the level is zero for the window that opens after it.
        book.setAsideQueueChanged(bytes: 0, spanSeconds: 0, packetAdded: false)
        #expect(setAside(book.read(at: 0)) == [0, 2, 30], "the window that saw the release still has the level it opened at")
        #expect(setAside(book.read(at: 0)) == [0, 0, 0], "after the release the queue is empty")

        // --- Any content reads at least 1 KiB.
        book.setAsideQueueChanged(bytes: 1, spanSeconds: 0, packetAdded: true)
        #expect(setAside(book.read(at: 0)) == [1, 1, 0])

        // --- The milliseconds are rounded, not cut: 3750 ticks of a 90 kHz clock are 41.67 ms.
        book.setAsideQueueChanged(bytes: 2, spanSeconds: 3750.0 / 90_000, packetAdded: true)
        #expect(setAside(book.read(at: 0)) == [1, 1, 42])
    }

    @Test("The gauge counts on the clock it was given, takes its lock for every report and read, and answers from any thread")
    func testTheGaugePublishesUnderALockOnItsInjectedClock() {
        let clock = ManualClock()
        let gauge = LiveCounterGauge(now: { clock.now })
        #expect(gauge.read() == .zero)
        let afterFirstRead = gauge.acquisitions
        #expect(afterFirstRead >= 1, "a read takes the lock")

        gauge.readerHeld(byVideoCap: true, byDeferredLimit: true)
        clock.advance(milliseconds: 750)
        gauge.corruptPacket(video: true)
        gauge.audioEnqueued(start: 1.0, end: 1.5, previousEnd: nil, clock: nil)
        let counted = gauge.read()
        #expect(counted.heldByVideoCap == 1 && counted.heldByVideoCapMilliseconds == 750)
        #expect(counted.deferredLimitHit == 1 && counted.deferredLimitHitMilliseconds == 750)
        #expect(counted.corruptVideoPackets == 1)
        #expect(gauge.acquisitions == afterFirstRead + 4)

        // Another thread reads it, with a limit: a gauge that waited for anything else would not answer.
        let answered = DispatchSemaphore(value: 0)
        let seen = HandedValue<LiveCounters?>(nil)
        Self.readOnAnotherThread { seen.set(gauge.read()); answered.signal() }
        #expect(Self.answers(answered, within: 10))
        #expect(seen.get()?.heldByVideoCap == 1)
    }

    /// Whether `semaphore` is signalled within `seconds`.
    private static func answers(_ semaphore: DispatchSemaphore, within seconds: Double) -> Bool {
        semaphore.wait(timeout: .now() + seconds) == .success
    }

    /// Run `work` on a thread of its own, not on a dispatch queue: the read that is being proved to need
    /// no feed queue must not need a pool worker either - while the whole suite runs, a block queued to
    /// the global queue was measured waiting up to 2.3 s for one (`CallbackProbe`).
    private static func readOnAnotherThread(_ work: @escaping @Sendable () -> Void) {
        let thread = Thread(block: work)
        thread.start()
    }

    // MARK: - On a stream

    private struct Rig {
        let pipeline: SoftwarePlaybackPipeline
        let video: ParkingVideoSink
        let audio: RecordingAudioSink
        let timeline: LockedTimeline
        let clock: ManualClock
    }

    private func tuning(videoDepth: Int = 4) -> LiveTuning {
        LiveTuning(
            analyzeDurationMicroseconds: 8_000_000,
            pumpBackoffMilliseconds: 5,
            gate: LiveTuning.Gate(marginMilliseconds: 250, maxWaitMilliseconds: 1500, holdFrames: 10_000, holdBytes: 1 << 40),
            videoDepth: videoDepth,
            skipUndecodableBeforeFirstKeyframe: true
        )
    }

    private func settle(_ pipeline: SoftwarePlaybackPipeline) {
        pipeline.waitForFeedQueue()
        pipeline.waitForFeedQueue()
    }

    /// A channel's bytes in a file, loaded and read as far as its caps let it, with the counters' clock in
    /// the test's hand (`live` nil is a film). `parked`: the feed queue stands still when `load` is over.
    /// A file and not a relay on loopback: a relay takes threads of its own, and the global queue is
    /// slow to give workers while the whole suite runs (`PumpDeferralTests.tuneIn`).
    private func tuneIn(
        _ stream: TransportStreamFixture, deferral: DeferredVideoQueue.Settings = DeferredVideoQueue.Settings(),
        live: Bool = true, parked: Bool = false, _ teardown: Teardown
    ) throws -> Rig {
        let clock = ManualClock()
        var timing = ManualTiming().timing
        timing.now = { clock.now }
        var pacing = SoftwarePlaybackPipeline.Pacing()
        pacing.deferredVideo = deferral
        let video = ParkingVideoSink(parksTheFeedQueue: parked)
        let audio = RecordingAudioSink()
        let timeline = LockedTimeline()
        let tuned = live ? tuning() : nil
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: timeline, pacing: pacing,
            allowHardwareDecode: false, live: tuned, timing: timing
        )
        teardown.add { pipeline.stop() }
        teardown.add { video.unpark() }
        let file = try stream.write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        try pipeline.load(url: file)
        if !parked { settle(pipeline) }
        return Rig(pipeline: pipeline, video: video, audio: audio, timeline: timeline, clock: clock)
    }

    private func drain(_ rig: Rig, rounds: Int) {
        for _ in 0..<rounds {
            settle(rig.pipeline)
            rig.video.playOut()
            rig.audio.playOut()
        }
        settle(rig.pipeline)
    }

    @Test("The demuxer's corrupt flag is counted per stream; a clean stream counts none")
    func testTheCorruptFlagOfTheDemuxerIsCountedPerStream() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let clean = try TransportStreamFixture.load().withAudioBehindThePicture(by: 0.3, pictures: 90)
        // One transport packet of each stream with a continuity counter that is off: a lost packet.
        let damagedVideo = try clean.withBrokenContinuity(ofPacket: 40, pid: TransportStreamFixture.videoPID)
        let damagedAudio = try clean.withBrokenContinuity(ofPacket: 8, pid: TransportStreamFixture.audioPID)

        // --- Counter-proof: the clean stream, read just as far
        let untouched = try tuneIn(clean, teardown)
        try #require(!untouched.video.enqueued.isEmpty && !untouched.audio.enqueued.isEmpty, "both streams must have been read")
        #expect(untouched.pipeline.liveCounters.corruptVideoPackets == 0)
        #expect(untouched.pipeline.liveCounters.corruptAudioPackets == 0)

        // --- A picture damaged
        let video = try tuneIn(damagedVideo, teardown)
        try #require(!video.audio.enqueued.isEmpty)
        let videoCounted = video.pipeline.liveCounters
        #expect(videoCounted.corruptVideoPackets >= 1, "the damaged picture was not counted")
        #expect(videoCounted.corruptAudioPackets == 0)

        // --- Sound damaged
        let audio = try tuneIn(damagedAudio, teardown)
        try #require(!audio.audio.enqueued.isEmpty)
        let audioCounted = audio.pipeline.liveCounters
        #expect(audioCounted.corruptAudioPackets >= 1, "the damaged sound was not counted")
        #expect(audioCounted.corruptVideoPackets == 0)
    }

    @Test("The reader held at the picture cap while the sound wants more is counted, and the queue's bound separately")
    func testTheReaderHeldByTheVideoCapIsCountedSeparatelyFromTheQueuesBound() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // The sound is 2 s behind the picture: 49 pictures at 24 a second.
        let stream = try TransportStreamFixture.load().withAudioBehindThePicture(by: 2.0)

        // --- A queue of half a second: the picture cap holds the reader, and the queue's bound does too
        var small = DeferredVideoQueue.Settings()
        small.maxSpanSeconds = 0.5
        let bounded = try tuneIn(stream, deferral: small, teardown)
        try #require(bounded.audio.enqueued.isEmpty, "the sound lies beyond the bound: the reader must stand at it")
        try #require(bounded.pipeline.deferredVideoForTesting.count > 0)
        bounded.clock.advance(milliseconds: 750)
        let held = bounded.pipeline.liveCounters
        #expect(held.heldByVideoCap == 1)
        #expect(held.heldByVideoCapMilliseconds == 750, "the episode is still open: it counts up to the read")
        #expect(held.deferredLimitHit == 1)
        #expect(held.deferredLimitHitMilliseconds == 750)

        // --- No queue: only the picture cap holds the reader; the bound has nothing to say
        let off = try tuneIn(stream, deferral: .off, teardown)
        try #require(off.audio.enqueued.isEmpty)
        off.clock.advance(milliseconds: 300)
        let offHeld = off.pipeline.liveCounters
        #expect(offHeld.heldByVideoCap == 1)
        #expect(offHeld.heldByVideoCapMilliseconds == 300)
        #expect(offHeld.deferredLimitHit == 0)
        #expect(offHeld.deferredLimitHitMilliseconds == 0)

        // --- A queue with room: the reader is never held, and goes on to the sound
        let roomy = try tuneIn(stream, teardown)
        try #require(!roomy.audio.enqueued.isEmpty)
        roomy.clock.advance(milliseconds: 500)
        let free = roomy.pipeline.liveCounters
        #expect(free.heldByVideoCap == 0 && free.heldByVideoCapMilliseconds == 0, "the reader was never held")
        #expect(free.deferredLimitHit == 0 && free.deferredLimitHitMilliseconds == 0)

        // --- Played out, the held reader goes on and is held again: two episodes, not one that went on
        drain(bounded, rounds: 3)
        #expect(bounded.pipeline.liveCounters.heldByVideoCap >= 2, "the episode that ended was counted once, the next one again")
    }

    @Test("The sound counters follow the running clock: the lowest lead, a gap when the clock runs past the sound, no jump in a clean stream")
    func testTheSoundCountersFollowTheRunningClock() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let rig = try tuneIn(try TransportStreamFixture.load().withAudioBehindThePicture(by: 1.0), teardown)
        rig.pipeline.play()
        settle(rig.pipeline)
        try #require(rig.timeline.rate == 1, "the clock must run")
        // Before the sound is handed on, the counters hold what the first run left: nothing measured at a standing clock.
        _ = rig.pipeline.liveCounters

        // --- The clock stands where it started; the sound is ahead of it
        drain(rig, rounds: 2)
        let ahead = rig.pipeline.liveCounters
        #expect(ahead.audioAheadMinMilliseconds > 0, "the sound was ahead of the clock: \(ahead.audioAheadMinMilliseconds) ms")
        #expect(ahead.audioGaps == 0)
        #expect(ahead.audioJumps == 0)
        #expect(rig.pipeline.liveCounters.audioAheadMinMilliseconds == 0, "a read starts the window over")

        // --- The clock runs a minute past it: what is handed on now is behind the clock
        rig.timeline.runOn(to: CMTime(seconds: 60, preferredTimescale: 90_000))
        drain(rig, rounds: 3)
        let dry = rig.pipeline.liveCounters
        #expect(dry.audioGaps == 1, "one run of late buffers is one gap: \(dry.audioGaps)")
        #expect(dry.audioGapMilliseconds > 0)
        #expect(dry.audioAheadMinMilliseconds < -10_000, "the clock was far past the sound: \(dry.audioAheadMinMilliseconds) ms")
        #expect(dry.audioJumps == 0, "the stream is continuous")
    }

    @Test("A film counts nothing and takes no lock for it; its counters read zero")
    func testAFilmCountsNothingAndTakesNoLock() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let film = try tuneIn(try TransportStreamFixture.load().withAudioBehindThePicture(by: 0.5), live: false, teardown)
        film.pipeline.play()
        drain(film, rounds: 6)
        try #require(!film.video.enqueued.isEmpty && !film.audio.enqueued.isEmpty, "the film must have played")
        #expect(film.pipeline.liveCounters == .zero)
        #expect(film.pipeline.liveCounters == .zero)
        #expect(!film.pipeline.liveMachineryForTesting.exists)
        #expect(film.pipeline.liveMachineryForTesting.lockAcquisitions == 0)
    }

    @Test("The counters can be read from any thread while the feed queue stands still")
    func testTheCountersAreReadableWhileTheFeedQueueStandsStill() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let rig = try tuneIn(try TransportStreamFixture.load().withAudioBehindThePicture(by: 2.0), parked: true, teardown)
        // The feed queue is parked: nothing that waits for it can answer.
        let pipeline = rig.pipeline
        let answered = DispatchSemaphore(value: 0)
        let seen = HandedValue<LiveCounters?>(nil)
        Self.readOnAnotherThread { seen.set(pipeline.liveCounters); answered.signal() }
        #expect(Self.answers(answered, within: 10), "the counters waited for the feed queue")
        #expect(seen.get() == LiveCounters.zero)
    }
}
