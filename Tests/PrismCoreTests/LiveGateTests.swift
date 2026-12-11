import Testing
import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Libavformat
@testable import PrismCore

// MARK: - Doubles

/// The clock, safe to start from three threads: a live pipeline starts it from the
/// feed queue (the sound, the hold cap), from the caller of `play()` and from the
/// gate's timer, and `RecordingTimeline` is a plain object for one thread.
/// It remembers every call. Its time does not run — except where a test says the
/// clock has "run on" (`runOn(to:)`): then `currentTime` reads that.
final class LockedTimeline: RenderTimeline, @unchecked Sendable {
    private let lock = NSLock()
    private var storedTime = CMTime.zero
    private var storedRate: Float = 0
    private var runningOn: CMTime?
    private var storedChanges: [(rate: Float, time: CMTime)] = []
    private var storedLastStart: UInt64?

    var currentTime: CMTime { lock.withLock { runningOn ?? storedTime } }
    var rate: Float { lock.withLock { storedRate } }

    func setRate(_ rate: Float, time: CMTime) {
        lock.withLock {
            storedRate = rate
            storedTime = time
            storedChanges.append((rate, time))
            if rate > 0 { storedLastStart = DispatchTime.now().uptimeNanoseconds }
        }
    }

    /// Every `setRate`, in order.
    var changes: [(rate: Float, time: CMTime)] { lock.withLock { storedChanges } }
    /// How often the clock was told to run.
    var starts: Int { lock.withLock { storedChanges.filter { $0.rate > 0 }.count } }
    /// When the clock was last told to run, on the uptime clock, in nanoseconds.
    var lastStartUptime: UInt64? { lock.withLock { storedLastStart } }

    /// The clock reads `time` from now on, whatever it was last set to.
    func runOn(to time: CMTime) { lock.withLock { runningOn = time } }

    func attach(_ sink: SampleBufferSink) {}
    func detach(_ sink: SampleBufferSink) {}
    func observeBoundary(_ time: CMTime, on queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> Any? { nil }
    func cancelBoundaryObserver(_ token: Any) {}
}

/// What a pipeline told its host, in the order it told it.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [LiveEvent] = []
    func record(_ event: LiveEvent) { lock.withLock { stored.append(event) } }
    /// The start's moments. Not libav's own lines (`.libavMessage`): what libav says depends on
    /// the FFmpeg build and the stream, and it lands among the moments at no fixed place, so a
    /// list of moments could not be compared with it in it.
    var events: [LiveEvent] { lock.withLock { stored.filter { if case .libavMessage = $0 { false } else { true } } } }
    /// Everything told, libav's lines included.
    var everything: [LiveEvent] { lock.withLock { stored } }
}

/// The pipeline's time, by hand: a gate's timer is captured and runs out when the
/// test says so, and the feed loop's sleeps are written down instead of slept.
/// Nothing in a test waits for a limit.
final class ManualTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var timers: [(milliseconds: Int, work: @Sendable () -> Void)] = []
    private var sleeps: [Int] = []

    var timing: SoftwarePlaybackPipeline.Timing {
        SoftwarePlaybackPipeline.Timing(
            after: { milliseconds, work in self.lock.withLock { self.timers.append((milliseconds, work)) } },
            pause: { milliseconds in self.lock.withLock { self.sleeps.append(milliseconds) } }
        )
    }

    /// The delays every timer was asked for, in the order they were set.
    var timerDelays: [Int] { lock.withLock { timers.map(\.milliseconds) } }
    /// How long the feed loop was asked to sleep, each time.
    var sleptMilliseconds: [Int] { lock.withLock { sleeps } }

    /// The limit of timer number `index` runs out — on the calling thread. A timer that was never
    /// set is a finding of the test, not a crash of the whole run.
    func fire(_ index: Int) {
        let work = lock.withLock { index < timers.count ? timers[index].work : nil }
        guard let work else {
            Issue.record("timer number \(index) was never set (set: \(timerDelays))")
            return
        }
        work()
    }
}

/// What a host does in a callback — reads the pipeline — done from another
/// thread, with a time limit. A callback that is called under one of the
/// pipeline's locks makes that thread wait for the lock the callback's own
/// thread holds: it never finishes, and the limit turns a deadlock into a
/// finding.
///
/// The reads run on a thread of their own and not on `DispatchQueue.global()`,
/// and the limit is long. While the whole suite runs, a block put on the global
/// queue waits for a worker thread the system is slow to start: the hop from
/// `async` to the block's first line was measured at 0.5 to 1.3 s in a run with
/// no more than the older suites, and at 2.2 s next to newer ones - a hop, not a
/// deadlock, and the old limit of 2 s turned it into a failure at
/// `UniversalVideoTests` (`hostReads.outcomes == [true]`). A thread that is
/// started by hand needs no worker from the pool. A passing run never waits for
/// the limit; only a deadlock does, and that is a finding whatever the limit.
final class CallbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var finished: [Bool] = []

    func read(_ reads: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        Thread {
            reads()
            done.signal()
        }.start()
        let ok = done.wait(timeout: .now() + 10) == .success
        lock.withLock { finished.append(ok) }
    }

    /// One entry per callback: did the reads come back?
    var outcomes: [Bool] { lock.withLock { finished } }
}

/// Everything a test started and has to stop, in the opposite order.
final class Teardown {
    private var steps: [() -> Void] = []
    func add(_ step: @escaping () -> Void) { steps.append(step) }
    func run() {
        for step in steps.reversed() { step() }
        steps = []
    }
}

/// Where, inside a seek of the feed queue, a test holds the queue still.
enum SeekPoint: String, CaseIterable {
    /// The source refuses the seek (a channel cannot seek): the seek ends where it began.
    case refused
    /// A renderer recovery has flushed the renderers and has not refilled them yet.
    case flush
    /// A renderer recovery has refilled the first picture: the clock is parked on it
    /// and the seek is about to end.
    case firstPicture
}

/// The feed queue held still inside a seek, so that the host's thread can act while
/// the seek is in flight: `arm(_:)`, make the seek happen, `waitUntilHeld()`, act,
/// `release()`. The doubles the pipeline calls (`FailableVideoSink`, the demux seam)
/// say where the queue is, and the queue stops at the point that was armed.
final class SeekPause: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: SeekPoint?
    private let arrived = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func arm(_ point: SeekPoint) { lock.withLock { armed = point } }

    /// The feed queue is at `point`. If a test armed it, the queue stops here until
    /// `release()` — and this returns true, once.
    @discardableResult
    func passing(_ point: SeekPoint) -> Bool {
        let hold = lock.withLock { () -> Bool in
            guard armed == point else { return false }
            armed = nil
            return true
        }
        guard hold else { return false }
        arrived.signal()
        released.wait()
        return true
    }

    /// The feed queue stands at the armed point. False if it did not get there in time.
    func waitUntilHeld() -> Bool { arrived.wait(timeout: .now() + 5) == .success }

    func release() { released.signal() }
}

/// A video renderer that fails on command (the pipeline answers with a renderer
/// recovery: a seek of its feed queue that flushes and refills) and says where that
/// recovery has got to (`SeekPause`).
final class FailableVideoSink: RecordingSink, VideoSampleSink {
    /// The pipeline's answer to a failure, which it runs on the queue it asked for.
    private struct Listener: @unchecked Sendable {
        let queue: DispatchQueue
        let handler: () -> Void
    }

    private let lock = NSLock()
    private let pause: SeekPause
    private var listener: Listener?
    private var flushedSinceLastPicture = false

    init(pause: SeekPause) {
        self.pause = pause
        super.init(capacity: 8)
    }

    func observeFailure(on queue: DispatchQueue, handler: @escaping () -> Void) {
        lock.withLock { listener = Listener(queue: queue, handler: handler) }
    }

    func stopObservingFailure() { lock.withLock { listener = nil } }

    /// The renderer reports that it can no longer render, as AVFoundation does on the
    /// queue the pipeline asked for. False if the pipeline is not listening.
    @discardableResult
    func fail() -> Bool {
        guard let listener = lock.withLock({ listener }) else { return false }
        listener.queue.async { listener.handler() }
        return true
    }

    func flush(removingDisplayedImage: Bool) {
        discardQueue()
        lock.withLock { flushedSinceLastPicture = true }
        pause.passing(.flush)
    }

    override func enqueue(_ sampleBuffer: CMSampleBuffer) {
        let first = lock.withLock { () -> Bool in
            defer { flushedSinceLastPicture = false }
            return flushedSinceLastPicture
        }
        if first { pause.passing(.firstPicture) }
        super.enqueue(sampleBuffer)
    }
}

// MARK: - Tests

/// When the clock of a live source starts (`LiveTuning.Gate`), what the feed loop
/// does while it is held, and what the pipeline tells its host about the start
/// (`LiveEvent`).
///
/// The sources are transport streams made out of the committed `h264_ac3_30s.ts`
/// (`TransportStreamFixture.withAudioBehindThePicture`) whose sound comes later in
/// the stream than the picture of the same timestamp, as a channel's does, behind a
/// loopback relay that answers one plain 200 with no `Accept-Ranges` — the input
/// the app really has for a channel, which cannot seek. A claim about a *live*
/// pipeline has its counter-proof in the same test: the same stream where the
/// condition is absent does the opposite, and the precondition is proven before
/// it is used.
///
/// A test whose claim is about the clock looks at the clock (and the state), one
/// whose claim is about the callback looks at the events: a failure of either says
/// which it is.
@Suite("Live start", .serialized)
struct LiveGateTests {

    // MARK: - Helpers

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    private struct Rig {
        let pipeline: SoftwarePlaybackPipeline
        let video: RecordingVideoSink
        let audio: RecordingAudioSink
        let timeline: LockedTimeline
        let events: EventLog
        let time: ManualTiming
    }

    /// - Parameter probe: when given, the callback also reads the pipeline from another
    ///   thread each time it is called (`CallbackProbe`), as a host's callback may.
    /// - Parameter deferral: the live pump's set-aside queue of compressed pictures
    ///   (`DeferredVideoQueue`); `nil` is the pipeline's default. A test that is about the
    ///   reader standing at its caps with the sound behind them - as the pump did before the
    ///   queue - passes `.off`; the pump with the queue is `PumpDeferralTests`.
    private func makeRig(
        live: LiveTuning?, timing: SoftwarePlaybackPipeline.Timing? = nil, probe: CallbackProbe? = nil,
        deferral: DeferredVideoQueue.Settings? = nil, _ teardown: Teardown
    ) -> Rig {
        let video = RecordingVideoSink()
        let audio = RecordingAudioSink()
        let timeline = LockedTimeline()
        let events = EventLog()
        let time = ManualTiming()
        var pacing = SoftwarePlaybackPipeline.Pacing()
        if let deferral { pacing.deferredVideo = deferral }
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: timeline, pacing: pacing,
            allowHardwareDecode: false, live: live, timing: timing ?? time.timing
        )
        pipeline.onLiveEvent = { [weak pipeline] event in
            events.record(event)
            guard let probe, let pipeline else { return }
            probe.read {
                _ = pipeline.state
                _ = pipeline.skippedPackets
                _ = pipeline.pendingVideoBytes
                _ = pipeline.decodedFootprint
                _ = pipeline.startGateForTesting?.snapshot
            }
        }
        teardown.add { pipeline.stop() }
        return Rig(pipeline: pipeline, video: video, audio: audio, timeline: timeline, events: events, time: time)
    }

    /// A loopback relay for one transport stream: every request gets the whole
    /// stream as a plain 200, no `Accept-Ranges` — what the app's own relay in
    /// front of a tuner does.
    private func relay(of stream: TransportStreamFixture, _ teardown: Teardown) async throws -> URL {
        let body = stream.data
        let origin = try ScriptedHTTPServer { _ in
            .respond(status: 200, headers: ["Content-Type": "video/mp2t"], body: body)
        }
        let root = try await origin.start()
        teardown.add { origin.stop() }
        return root.appendingPathComponent("live.ts")
    }

    /// The channel's tuning with what a test of the gate has to set: an analysis
    /// long enough to see sound that comes this late in the stream (the probe stops
    /// at the first analysed stream's limit, and a track it has seen no packet of
    /// has no parameters), a video queue short enough that the reader has not
    /// reached the sound when `play()` comes, and everything the test is not about
    /// at a value that cannot decide it.
    private func tuning(
        videoDepth: Int = 4, margin: Int = 250, maxWait: Int = 1500,
        holdFrames: Int = 10_000, holdBytes: Int = 1 << 40, backoff: Int = 5,
        skipsTheJoin: Bool = true
    ) -> LiveTuning {
        LiveTuning(
            analyzeDurationMicroseconds: 8_000_000,
            pumpBackoffMilliseconds: backoff,
            gate: LiveTuning.Gate(
                marginMilliseconds: margin, maxWaitMilliseconds: maxWait,
                holdFrames: holdFrames, holdBytes: holdBytes
            ),
            videoDepth: videoDepth,
            skipUndecodableBeforeFirstKeyframe: skipsTheJoin
        )
    }

    /// The feed queue has done what it was given — and what that work gave it in
    /// turn: a `play()` that queues its pump on its way out leaves work behind one
    /// barrier, which then runs while the test thread goes on and reads the same
    /// sinks. Two barriers wait for the pump too; a pipeline that queues nothing
    /// from inside its queue is not slowed by the second.
    private func settle(_ pipeline: SoftwarePlaybackPipeline) {
        pipeline.waitForFeedQueue()
        pipeline.waitForFeedQueue()
    }

    /// A channel on a relay: probed the way the app probes one and handed to a
    /// pipeline that has loaded it and read as far as its caps let it.
    private func tuneIn(
        _ stream: TransportStreamFixture, live: LiveTuning, timing: SoftwarePlaybackPipeline.Timing? = nil,
        probe: CallbackProbe? = nil, deferral: DeferredVideoQueue.Settings? = nil, _ teardown: Teardown
    ) async throws -> Rig {
        let url = try await relay(of: stream, teardown)
        let probed = try await SourceProbe.openDetached(url: url, live: live)
        let rig = makeRig(live: live, timing: timing, probe: probe, deferral: deferral, teardown)
        try rig.pipeline.load(probed: probed)
        settle(rig.pipeline)
        return rig
    }

    /// A channel on a relay, loaded by a pipeline **whose feed queue stands still from the moment `load`
    /// is over** (`ParkingVideoSink`), with the pipeline's default set-aside queue: the reader has read
    /// nothing but the first picture, and `play()` reaches it so, as a `play()` does that comes before a
    /// live source has delivered the sound. The test lets the reader go with `video.unpark()`. Until
    /// then nothing may wait for the feed queue: not `settle`, not `pendingVideoFramesForTesting`.
    private struct ParkedRig {
        let pipeline: SoftwarePlaybackPipeline
        let video: ParkingVideoSink
        let audio: RecordingAudioSink
        let timeline: LockedTimeline
        let events: EventLog
        let time: ManualTiming
        /// How far the decoded sound reached (`LiveStartGate.snapshot.decodedAudioEnd`; invalid when there was none)
        /// at the moment the clock started - which the event that says so does not carry. `nil` before the start.
        let heardAtTheStart: HandedValue<CMTime?>
    }

    private func tuneInParked(
        _ stream: TransportStreamFixture, live: LiveTuning, _ teardown: Teardown
    ) async throws -> ParkedRig {
        let url = try await relay(of: stream, teardown)
        let probed = try await SourceProbe.openDetached(url: url, live: live)
        let video = ParkingVideoSink(parksTheFeedQueue: true)
        let audio = RecordingAudioSink()
        let timeline = LockedTimeline()
        let events = EventLog()
        let time = ManualTiming()
        let heardAtTheStart = HandedValue<CMTime?>(nil)
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: timeline,
            allowHardwareDecode: false, live: live, timing: time.timing
        )
        pipeline.onLiveEvent = { [weak pipeline] event in
            events.record(event)
            // Said after the clock started and with no lock held: what the gate had in hand is what started it.
            guard case .clockStarted = event, let gate = pipeline?.startGateForTesting,
                  heardAtTheStart.get() == nil else { return }
            heardAtTheStart.set(gate.snapshot.decodedAudioEnd)
        }
        teardown.add { pipeline.stop() }
        // Runs first: a parked feed queue would keep `stop()` waiting.
        teardown.add { video.unpark() }
        try pipeline.load(probed: probed)
        return ParkedRig(
            pipeline: pipeline, video: video, audio: audio, timeline: timeline, events: events, time: time,
            heardAtTheStart: heardAtTheStart)
    }

    /// The renderers play out what they hold and ask for more, `rounds` times —
    /// what a clock that runs does to their queues.
    private func drain(_ rig: Rig, rounds: Int) {
        for _ in 0..<rounds {
            settle(rig.pipeline)
            rig.video.playOut()
            rig.audio.playOut()
        }
        settle(rig.pipeline)
    }

    /// What the pipeline counts as a decoded picture's size: the planes as allocated.
    private func decodedBytes(of buffer: CMSampleBuffer) -> Int {
        guard let image = CMSampleBufferGetImageBuffer(buffer) else { return 0 }
        var total = 0
        for plane in 0..<CVPixelBufferGetPlaneCount(image) {
            total += CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane)
        }
        return total
    }

    private func end(of buffer: CMSampleBuffer) -> CMTime {
        CMSampleBufferGetPresentationTimeStamp(buffer) + CMSampleBufferGetDuration(buffer)
    }

    private func seconds(_ time: CMTime) -> Double { CMTimeGetSeconds(time) }

    /// Wait, in small steps, for something another thread does: up to `limit` seconds.
    private func poll(for limit: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !condition() {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return true
    }

    /// A pipeline whose feed queue a test can hold still inside a seek (`SeekPause`),
    /// on a renderer that can fail (`FailableVideoSink`), with a seek that can be
    /// refused. `live` nil is a film.
    private struct SeekRig {
        let pipeline: SoftwarePlaybackPipeline
        let video: FailableVideoSink
        let timeline: LockedTimeline
        let time: ManualTiming
        let pause: SeekPause
    }

    private func makeSeekRig(live: LiveTuning?, _ teardown: Teardown) -> SeekRig {
        let pause = SeekPause()
        let video = FailableVideoSink(pause: pause)
        let timeline = LockedTimeline()
        let time = ManualTiming()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: RecordingAudioSink(), timeline: timeline,
            allowHardwareDecode: false, live: live, timing: time.timing,
            // The seek the test armed (`SeekPoint.refused`) is refused, as a channel's is;
            // every other one is the real thing.
            demuxSeek: { input, target in
                if pause.passing(.refused) { return -1 }
                return avformat_seek_file(input, -1, Int64.min, target, target, AVSEEK_FLAG_BACKWARD)
            }
        )
        teardown.add { pipeline.stop() }
        // A feed queue left standing inside a seek (a test that failed on its way there)
        // must not keep `stop()` waiting: this runs first.
        teardown.add { pause.release() }
        return SeekRig(pipeline: pipeline, video: video, timeline: timeline, time: time, pause: pause)
    }

    /// What the host sees of a pipeline that is asked to play or pause: the state, and
    /// whether the clock runs. They must not be told apart in two halves.
    private struct Reading: Equatable, CustomStringConvertible {
        let state: SoftwarePlaybackPipeline.State
        let rate: Float
        init(_ state: SoftwarePlaybackPipeline.State, _ rate: Float) {
            self.state = state
            self.rate = rate
        }
        var description: String { "\(state.rawValue), clock at rate \(rate)" }
    }

    private func reading(of rig: SeekRig) -> Reading { Reading(rig.pipeline.state, rig.timeline.rate) }

    /// A seek of the rig's feed queue, held still at `point` while the host's call
    /// `command` is made on this thread, then let go and waited for.
    /// - Returns: what the pipeline read while the seek stood there, and after it ended.
    private func interruptedSeek(
        _ rig: SeekRig, at point: SeekPoint, host command: () -> Void = {}
    ) throws -> (during: Reading, after: Reading) {
        rig.pause.arm(point)
        switch point {
        case .refused:
            rig.pipeline.seek(to: CMTime(seconds: 3, preferredTimescale: 90_000))
        case .flush, .firstPicture:
            try #require(rig.video.fail(), "the pipeline does not listen to its renderer")
        }
        let held = rig.pause.waitUntilHeld()
        var during = reading(of: rig)
        if held {
            command()
            during = reading(of: rig)
        }
        // Let go whether it stood there or not: a failure of the test must not park the queue.
        rig.pause.release()
        try #require(held, "the feed queue never reached the point \(point.rawValue) of a seek")
        settle(rig.pipeline)
        return (during, reading(of: rig))
    }

    /// Matroska with AC-3 in it (`h264_ac3_51_20s.mkv`), the blocks of the audio track
    /// torn in the places the test says: the first two bytes of a block are the AC-3 sync
    /// word, and `FF FF` is what a block looks like to the decoder when the join landed in
    /// the middle of a frame. Matroska because it hands the decoder every block as it is; a
    /// transport stream's AC-3 is re-framed by libavformat's parser, which drops what it
    /// cannot sync on.
    private func tornAC3File(blocks: Range<Int>) throws -> URL {
        var bytes = [UInt8](try Data(contentsOf: fixture("h264_ac3_51_20s.mkv")))
        // SimpleBlock of track 2: 82, a 16-bit timecode, the flags (keyframe), then the AC-3 frame.
        var blockStarts: [Int] = []
        for index in 4..<(bytes.count - 1)
        where bytes[index] == 0x0B && bytes[index + 1] == 0x77 && bytes[index - 1] == 0x80 && bytes[index - 4] == 0x82 {
            blockStarts.append(index)
        }
        try #require(blockStarts.count == 625, "the fixture has 625 AC-3 blocks (20 s of 32 ms frames)")
        for block in blocks {
            bytes[blockStarts[block]] = 0xFF
            bytes[blockStarts[block] + 1] = 0xFF
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("prismcore-live-\(UUID().uuidString).mkv")
        try Data(bytes).write(to: url)
        return url
    }

    private func isClockStart(_ event: LiveEvent) -> Bool {
        if case .clockStarted = event { return true } else { return false }
    }

    private func isAudioLate(_ event: LiveEvent) -> Bool {
        if case .audioLate = event { return true } else { return false }
    }

    // MARK: - The clock waits for the sound

    @Test("A live clock waits for sound that covers its first picture; a film's starts at once")
    func testTheClockWaitsForAudioThatCoversTheFirstPicture() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // A channel's sound comes later in the stream than the picture of its own time: here 1.8 s.
        let stream = try TransportStreamFixture.load().withAudioBehindThePicture(by: 1.8)

        // --- A live channel, with two margins
        for marginMilliseconds in [250, 1000] {
            // The set-aside queue is off: this test is about a clock that waits for sound the reader has
            // not reached when `play()` comes. (With the queue the reader reaches it - `PumpDeferralTests`.)
            let rig = try await tuneIn(stream, live: tuning(margin: marginMilliseconds), deferral: .off, teardown)
            let gate = try #require(rig.pipeline.startGateForTesting)
            let anchor = try #require(gate.snapshot.anchor)

            // The precondition: the picture is in hand and the clock is parked on it; the sound is not
            // in hand, so a clock that did not wait would start without it.
            try #require(!rig.video.enqueued.isEmpty)
            try #require(rig.audio.enqueued.isEmpty, "the sound must come after the reader has stopped at its caps")
            try #require(!gate.snapshot.decodedAudioEnd.isValid)
            try #require(rig.timeline.starts == 0)

            rig.pipeline.play()
            settle(rig.pipeline)

            // The clock started once, on the first picture ...
            #expect(rig.timeline.starts == 1)
            #expect(rig.timeline.rate == 1)
            #expect(rig.timeline.changes.last?.time == anchor)
            // ... and not before sound that reaches the margin past that picture was decoded — nor much
            // after: the first buffer that covers it opened the gate. (An AC-3 frame is 32 ms.) The sound
            // is in hand only because the reader went on past its caps while the clock was held.
            let covered = seconds(gate.snapshot.decodedAudioEnd - anchor)
            #expect(covered >= Double(marginMilliseconds) / 1000, "margin \(marginMilliseconds) ms: sound reaches \(covered) s past the picture")
            #expect(covered < Double(marginMilliseconds) / 1000 + 0.04, "margin \(marginMilliseconds) ms: sound reaches \(covered) s past the picture")
            #expect(!rig.audio.enqueued.isEmpty)
        }

        // --- The same stream as a film (the file, no live tuning): the clock starts at once, with no
        // sound in hand — the case the gate is for.
        let file = try stream.write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        let film = makeRig(live: nil, teardown)
        try film.pipeline.load(url: file)
        settle(film.pipeline)
        try #require(film.pipeline.selectedAudioStreamIndex != nil, "the film has its sound track, only later")
        try #require(film.audio.enqueued.isEmpty, "the same precondition: no sound in hand")
        film.pipeline.play()
        settle(film.pipeline)
        #expect(film.timeline.starts == 1)
        #expect(film.timeline.rate == 1)
        #expect(film.audio.enqueued.isEmpty, "a film's clock does not wait for sound")
    }

    // MARK: - The time limit

    @Test("The gate opens at its time limit when the sound does not come, and not before")
    func testTheGateOpensAtItsTimeLimit() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let source = try TransportStreamFixture.load()
        // Sound that never covers the first picture: one audio PES (224 ms of it) in a stream of 120 pictures.
        let silent = try source.withAudioBehindThePicture(by: 0.5, firstAudioPES: 1, pictures: 120)
        let limit = 400
        let live = tuning(margin: 1000, maxWait: limit)

        // --- The sound does not come: the clock is held, then the limit runs out
        let held = try await tuneIn(silent, live: live, teardown)
        let heldGate = try #require(held.pipeline.startGateForTesting)
        let anchor = try #require(heldGate.snapshot.anchor)
        // The precondition: the sound track is known and a little of its sound is in hand — less than the margin asks.
        try #require(heldGate.snapshot.decodedAudioEnd.isValid, "some sound must have come")
        try #require(seconds(heldGate.snapshot.decodedAudioEnd - anchor) < 1.0)

        held.pipeline.play()
        settle(held.pipeline)
        // Asked to play, the clock waits: the state follows the host's request, the clock the gate.
        #expect(held.pipeline.state == .playing)
        #expect(held.timeline.starts == 0)
        #expect(heldGate.snapshot.isHolding)
        // The reader read on past its caps to the end of the stream, looking for sound that did not come.
        #expect(held.pipeline.pendingVideoFramesForTesting > 16)
        // One timer, set by `play()`, for the tuning's limit.
        #expect(held.time.timerDelays == [limit])

        held.time.fire(0)
        #expect(held.timeline.starts == 1)
        #expect(held.timeline.rate == 1)
        #expect(held.timeline.changes.last?.time == anchor)
        #expect(!heldGate.snapshot.isHolding)
        held.time.fire(0)
        #expect(held.timeline.starts == 1, "a limit that runs out twice starts the clock once")

        // --- A stopped pipeline's clock does not start when the limit runs out. (Counter-proof: the pipeline above.)
        let stopped = try await tuneIn(silent, live: live, teardown)
        stopped.pipeline.play()
        settle(stopped.pipeline)
        let stoppedGate = try #require(stopped.pipeline.startGateForTesting)
        try #require(stoppedGate.snapshot.isHolding)
        try #require(stopped.time.timerDelays == [limit])
        stopped.pipeline.stop()
        stopped.time.fire(0)
        #expect(stopped.timeline.starts == 0)
        #expect(stopped.pipeline.state == .idle)

        // --- A pause ends the hold, and the limit of the hold that ended starts nothing
        let paused = try await tuneIn(silent, live: live, teardown)
        let pausedGate = try #require(paused.pipeline.startGateForTesting)
        paused.pipeline.play()
        settle(paused.pipeline)
        try #require(pausedGate.snapshot.isHolding)
        paused.pipeline.pause()
        settle(paused.pipeline)
        #expect(paused.pipeline.state == .paused)
        #expect(!pausedGate.snapshot.isHolding)
        paused.time.fire(0)
        #expect(paused.timeline.starts == 0, "the limit of a hold a pause ended starts the clock of nobody")
        // Playing again is a new hold with a new limit: the old limit, run out again, is still not its own.
        paused.pipeline.play()
        settle(paused.pipeline)
        #expect(pausedGate.snapshot.isHolding)
        #expect(paused.time.timerDelays == [limit, limit])
        paused.time.fire(0)
        #expect(paused.timeline.starts == 0)
        paused.time.fire(1)
        #expect(paused.timeline.starts == 1)

        // --- The sound comes before the limit: it opens the gate, and the limit finds it open. (The stream
        // of the first test: the sound is 1.8 s behind the picture, beyond what the reader has queued before
        // `play()` — 16 pictures at this tuning's depth, 24 at a film's.)
        let lagged = try source.withAudioBehindThePicture(by: 1.8)
        // (The set-aside queue is off: with it the reader has the sound in hand before `play()`.)
        let sound = try await tuneIn(lagged, live: tuning(margin: 250, maxWait: limit), deferral: .off, teardown)
        let soundGate = try #require(sound.pipeline.startGateForTesting)
        // The precondition: at `play()` no sound is in hand, so something has to be waited for.
        try #require(sound.timeline.starts == 0)
        try #require(!soundGate.snapshot.decodedAudioEnd.isValid)
        sound.pipeline.play()
        settle(sound.pipeline)
        try #require(sound.time.timerDelays == [limit])
        #expect(sound.timeline.starts == 1, "the clock started before its limit ran out")
        #expect(soundGate.snapshot.decodedAudioEnd.isValid, "the sound opened it: no limit ran out, no cap was in the way")
        sound.time.fire(0)
        #expect(sound.timeline.starts == 1, "the limit finds the gate open")

        // --- And on the real clock: a short limit, and the gate does not open before it runs out.
        let shortLimit = 150
        let real = try await tuneIn(
            silent, live: tuning(margin: 1000, maxWait: shortLimit), timing: .real, teardown)
        let begun = DispatchTime.now().uptimeNanoseconds
        real.pipeline.play()
        try #require(poll(for: 5) { real.timeline.starts == 1 }, "the gate never opened")
        let startedAt = try #require(real.timeline.lastStartUptime)
        #expect(Double(startedAt - begun) / 1e9 >= Double(shortLimit - 10) / 1000, "the clock started before its limit")
    }

    // MARK: - The app's wait of 3500 ms

    // The app builds its own `LiveTuning` and raises the gate's wait from the library's 1500 ms to 3500 ms; the rest of
    // the gate is the library's default (margin 250 ms, 96 pictures, 128 MiB), and so is the set-aside queue. The
    // library's own default stays at 1500 (`testTheLiveTuningCarriesTheMeasuredValuesOfItsNewFields`). The two tests
    // below say what the library does at the app's number: for a sound that never comes, and for a sound that comes
    // later than the old wait and sooner than the new one.

    @Test("At the app's wait of 3500 ms a sound that never comes ends the hold by the timer, inside the set-aside bounds, and the stream plays on")
    func testTheGateAtTheAppsCapStartsTheClockByTheTimerForAStreamWhoseSoundNeverComesAndTheStreamPlaysOn() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // One audio PES (224 ms of sound: less than the margin) in a stream of 120 pictures: the sound track is known
        // and its sound never covers the first picture.
        let silent = try TransportStreamFixture.load().withAudioBehindThePicture(by: 0.5, firstAudioPES: 1, pictures: 120)
        let cap = 3500
        let appGate = tuning(margin: 250, maxWait: cap, holdFrames: 96, holdBytes: 128 << 20)

        // --- Counter-proof: with no queue to set pictures aside in (the library before the queue), the gate's own cap
        // of 96 pictures ends the same hold long before the wait: it is the queue that leaves the timer the last word.
        let withoutQueue = try await tuneIn(silent, live: appGate, deferral: .off, teardown)
        withoutQueue.pipeline.play()
        settle(withoutQueue.pipeline)
        #expect(withoutQueue.time.timerDelays == [cap])
        #expect(withoutQueue.events.events.filter(isClockStart) == [.clockStarted(by: .holdCap)])
        #expect(withoutQueue.timeline.starts == 1)

        // --- The app's pipeline: the set-aside queue is on (the default)
        let rig = try await tuneIn(silent, live: appGate, teardown)
        let gate = try #require(rig.pipeline.startGateForTesting)
        let anchor = try #require(gate.snapshot.anchor)
        // The precondition: some of the sound is in hand, less than the margin asks (so a clock that did not wait
        // would start without the rest), and the reader stands at the cap of a running clock (4 x the depth of 4).
        try #require(gate.snapshot.decodedAudioEnd.isValid, "some sound must have come")
        try #require(seconds(gate.snapshot.decodedAudioEnd - anchor) < 0.25)
        try #require(rig.timeline.starts == 0)
        try #require(rig.pipeline.pendingVideoFramesForTesting <= 16, "the reader must stand at the cap of a running clock")

        rig.pipeline.play()
        settle(rig.pipeline)
        // Asked to play, the clock waits, and for one timer: the app's wait, not the library's 1500 ms.
        #expect(rig.pipeline.state == .playing)
        #expect(rig.time.timerDelays == [cap])
        #expect(rig.timeline.starts == 0)
        #expect(gate.snapshot.isHolding)
        // The reader read on while the clock was held: past the 16 pictures a running clock allows, to the gate's own
        // cap of 96 decoded pictures - and the pictures after it wait compressed, so that cap did not open the gate.
        #expect(rig.pipeline.pendingVideoFramesForTesting == 96)
        #expect(rig.pipeline.deferredVideoForTesting.count > 0)
        // The hold is bounded: the compressed pictures stayed inside the queue's bounds (4 s of stream, 6 MiB), which
        // were never reached, and the reader was never stopped by a cap. (The queue was used, or the bounds say nothing.)
        let counted = rig.pipeline.liveCounters
        try #require(counted.deferredPackets > 0 && counted.deferredPeakMilliseconds > 0, "the queue must have been used")
        #expect(counted.deferredPeakMilliseconds <= 4000, "the queue held \(counted.deferredPeakMilliseconds) ms")
        #expect(counted.deferredPeakKiB <= 6 * 1024, "the queue held \(counted.deferredPeakKiB) KiB")
        #expect(counted.deferredLimitHit == 0)
        #expect(counted.heldByVideoCap == 0)

        // --- The timer runs out: the clock starts by it, at the first picture, and the sound is not in hand.
        rig.time.fire(0)
        #expect(rig.timeline.starts == 1)
        #expect(rig.timeline.rate == 1)
        #expect(rig.timeline.changes.last?.time == anchor)
        #expect(!gate.snapshot.isHolding)
        #expect(rig.events.events.filter(isClockStart) == [.clockStarted(by: .timer)])
        #expect(seconds(gate.snapshot.decodedAudioEnd - anchor) < 0.25, "the sound did not open it")

        // --- And the stream plays on: the renderers take what was held and the reader goes on to the end of the
        // stream; nothing is left held, nothing failed, the start is said once.
        let atTheStart = rig.video.enqueued.count
        drain(rig, rounds: 20)
        #expect(rig.video.enqueued.count > atTheStart)
        #expect(rig.video.enqueued.count == 120, "every picture of the stream reached the renderer")
        #expect(rig.pipeline.pendingVideoFramesForTesting == 0)
        #expect(rig.pipeline.deferredVideoForTesting.count == 0)
        #expect(rig.pipeline.state == .playing)
        #expect(rig.pipeline.failureError == nil)
        #expect(rig.timeline.starts == 1)
        #expect(rig.events.events.filter(isClockStart) == [.clockStarted(by: .timer)])
    }

    @Test("A sound 2.2 s behind its picture is missed by a wait of 1500 ms, which starts the clock without it, and caught by the app's 3500 ms, which starts it by the sound")
    func testASoundTwoPointTwoSecondsBehindIsMissedByTheLimitOf1500AndCaughtByTheCapOf3500() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // A channel whose sound comes late, in miniature: 2.2 s behind the picture of its time - later than the
        // library's wait of 1500 ms and sooner than the app's 3500 ms.
        let lag = 2.2
        let channel = try TransportStreamFixture.load().withAudioBehindThePicture(by: lag)

        // Wall time, by hand. A live source delivers at the pace of its own pictures, so sound that is `lag` behind
        // its picture reaches the pipeline `lag` after that picture does - `play()` comes with the first picture - and
        // it plays as it arrives: the margin's worth of it, which opens the gate, is here `margin` later. The gate's
        // timer runs out when the pipeline said it would. Whichever is first happens first. The relay of these tests
        // answers at once and has no pace, so the test keeps the time: it takes the moment the timer runs out from
        // what the pipeline asked for (`timerDelays`), puts it against the moment the sound is here, and holds the
        // reader (`ParkedRig`) until it is the sound's turn. What the gate then does with the two, in either order,
        // is the library's.
        let margin = 250
        let soundArrives = Int(lag * 1000)
        let soundOpensTheGate = soundArrives + margin
        try #require(1500 < soundOpensTheGate && soundOpensTheGate < 3500, "the sound must fall between the two waits")

        for (limit, opener) in [(1500, GateOpener.timer), (3500, GateOpener.audio)] {
            let rig = try await tuneInParked(
                channel, live: tuning(margin: margin, maxWait: limit, holdFrames: 96, holdBytes: 128 << 20), teardown)
            let gate = try #require(rig.pipeline.startGateForTesting)
            let anchor = try #require(gate.snapshot.anchor)
            // The precondition: the first picture is in hand and the sound is not: something has to be waited for.
            try #require(!gate.snapshot.decodedAudioEnd.isValid, "wait \(limit): the sound must not be in hand yet")
            try #require(rig.timeline.starts == 0)

            rig.pipeline.play()
            try #require(gate.snapshot.isHolding, "wait \(limit): the gate must hold")
            try #require(rig.time.timerDelays == [limit], "wait \(limit): the timer must be set for the wait")
            let timerRunsOut = rig.time.timerDelays[0]

            if timerRunsOut < soundOpensTheGate {
                // --- The wait is over before the sound is here: the clock starts without it (the silent start) ...
                rig.time.fire(0)
                #expect(rig.timeline.starts == 1, "wait \(limit)")
                #expect(rig.timeline.changes.last?.time == anchor, "wait \(limit)")
                #expect(rig.events.events.filter(isClockStart) == [.clockStarted(by: .timer)], "wait \(limit)")
                #expect(!gate.snapshot.decodedAudioEnd.isValid, "wait \(limit): no sound was in hand when the clock started")
                // ... the clock runs on until the sound is here ...
                let runOn = anchor + CMTime(value: CMTimeValue(soundArrives - timerRunsOut), timescale: 1000)
                rig.timeline.runOn(to: runOn)
                rig.video.unpark()
                settle(rig.pipeline)
                // ... and what comes is behind it: the first buffers are in the clock's past, and the renderer drops them.
                #expect(seconds(gate.snapshot.decodedAudioEnd - anchor) >= Double(margin) / 1000, "wait \(limit): the sound did come")
                let late = rig.audio.enqueued.prefix { end(of: $0) < runOn }.count
                try #require(late >= 1, "wait \(limit): some of the sound is behind the clock")
                #expect(rig.events.events.filter(isAudioLate) == [.audioLate(count: late)], "wait \(limit)")
            } else {
                // --- The sound is here before the wait is over: it opens the gate, and the timer finds it open.
                rig.video.unpark()
                settle(rig.pipeline)
                #expect(rig.timeline.starts == 1, "wait \(limit): the clock started before its wait ran out")
                #expect(rig.timeline.changes.last?.time == anchor, "wait \(limit)")
                #expect(rig.events.events.filter(isClockStart) == [.clockStarted(by: .audio)], "wait \(limit)")
                // The sound opened it as soon as it covered the margin - the first buffer that did, within an AC-3
                // frame of 32 ms - and not when more of it was in hand ...
                let heard = try #require(rig.heardAtTheStart.get(), "wait \(limit): the start was not seen")
                let covered = seconds(heard - anchor)
                #expect(covered >= Double(margin) / 1000, "wait \(limit): sound reaches \(covered) s past the picture")
                #expect(covered < Double(margin) / 1000 + 0.04, "wait \(limit): sound reaches \(covered) s past the picture")
                // ... and a sound that plays as it arrives is here before the wait is over only if the gate asked no more of
                // it: one that wanted more would have been waited for past the wait, and the timer would have been first.
                #expect(Double(soundArrives) + covered * 1000 < Double(limit), "wait \(limit): the sound that opened the gate came after it")
                #expect(!gate.snapshot.isHolding, "wait \(limit)")
                rig.time.fire(0)
                #expect(rig.timeline.starts == 1, "wait \(limit): the timer finds the gate open")
                #expect(rig.events.events.filter(isAudioLate).isEmpty, "wait \(limit): nothing of the sound was late")
            }
            // The two waits end differently, and each ends once.
            #expect(rig.events.events.filter(isClockStart) == [.clockStarted(by: opener)], "wait \(limit)")
            #expect(rig.pipeline.state == .playing, "wait \(limit)")
            #expect(rig.pipeline.failureError == nil, "wait \(limit)")
        }
    }

    // MARK: - The hold cap

    @Test("The gate opens when the held pictures reach their cap, frames or bytes, and not below it")
    func testTheGateOpensWhenTheHeldPicturesReachTheirCap() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // Sound three seconds behind the picture: far enough that more pictures are held before it than the caps
        // below — and the caps are above what the reader has queued before `play()` (16 pictures at this tuning's
        // depth, 24 at a film's), so it is the hold that crosses them.
        let stream = try TransportStreamFixture.load().withAudioBehindThePicture(by: 3.0)

        // The set-aside queue is off: the caps of the HOLD are what the test is about, with the reader
        // standing where they stop it. (With the queue, the pictures past a cap wait compressed and the
        // sound opens the gate; its own cap is `PumpDeferralTests`.)
        /// A channel asked to play: how many pictures it held when it was done, whether it had sound, how
        /// often its clock started, and what one decoded picture is in bytes.
        func play(_ live: LiveTuning) async throws -> (pictures: Int, sound: Bool, starts: Int, frameBytes: Int) {
            let rig = try await tuneIn(stream, live: live, deferral: .off, teardown)
            let gate = try #require(rig.pipeline.startGateForTesting)
            let frameBytes = decodedBytes(of: try #require(rig.video.enqueued.first))
            try #require(rig.timeline.starts == 0 && frameBytes > 0)
            rig.pipeline.play()
            settle(rig.pipeline)
            return (rig.pipeline.pendingVideoFramesForTesting, gate.snapshot.decodedAudioEnd.isValid,
                    rig.timeline.starts, frameBytes)
        }

        // --- The frame cap: the clock starts when 40 pictures are held, with no sound in hand
        let byFrames = try await play(tuning(holdFrames: 40))
        #expect(byFrames.starts == 1)
        #expect(byFrames.pictures == 40)
        #expect(!byFrames.sound, "the cap opened it, not the sound")
        let frameBytes = byFrames.frameBytes

        // --- The byte cap, with the frame cap out of the way: 40 and a half pictures' worth of bytes
        // is reached by the 41st.
        let byBytes = try await play(tuning(holdBytes: 40 * frameBytes + frameBytes / 2))
        #expect(byBytes.starts == 1)
        #expect(byBytes.pictures == 41)
        #expect(!byBytes.sound, "the cap opened it, not the sound")

        // --- Counter-proof: with neither cap in the way the same stream holds on past both numbers,
        // and it is the sound that opens the gate.
        let uncapped = try await play(tuning())
        #expect(uncapped.starts == 1)
        #expect(uncapped.sound, "the sound opened it")
        #expect(uncapped.pictures > 41, "the gate stayed shut while 40 and 41 pictures were held")
    }

    // MARK: - The events

    @Test("Every start reports its moments as events, once each and in the order they happen")
    func testEveryStartReportsItsMomentsAsEvents() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let source = try TransportStreamFixture.load()
        let probe = CallbackProbe()
        let startup: [LiveEvent] = [
            .firstStartablePacket, .blankedFirstAccessUnit, .blankedRoutedByParameterSets, .firstPictureDecoded, .blankedFirstPictureFields,
            .firstPictureEnqueued,
        ]
        func isLate(_ event: LiveEvent) -> Bool { if case .audioLate = event { return true } else { return false } }

        // --- 1. A channel joined mid-GOP, its first audio frame torn, its sound behind the picture: the
        // clock waits, the join is reported when both streams are over it, and the sound opens the gate.
        var join = try source.joined(picturesBeforeKeyframe: 6).stream
        try join.tearAudioFrame(inPES: 0)
        let one = try await tuneIn(try join.withAudioBehindThePicture(by: 1.5), live: tuning(), probe: probe, teardown)
        one.pipeline.play()
        settle(one.pipeline)
        let first = startup + [.skippedPackets(video: 6, audio: 1), .clockStarted(by: .audio)]
        #expect(one.events.moments == first)
        // Once each: the stream goes on, the clock is paused and played, and nothing is said again.
        one.pipeline.pause()
        one.pipeline.play()
        drain(one, rounds: 6)
        #expect(one.events.moments == first)

        // --- 2. No sound by the time 20 pictures are held: the cap opens the gate, the clock runs on, the
        // sound that comes is behind it — and the host is told how many buffers were, once.
        let intact = try source.withAudioBehindThePicture(by: 2.0)
        // (The set-aside queue is off: with it the sound is reached and opens the gate before the cap.)
        let two = try await tuneIn(intact, live: tuning(holdFrames: 20), probe: probe, deferral: .off, teardown)
        let twoGate = try #require(two.pipeline.startGateForTesting)
        let twoAnchor = try #require(twoGate.snapshot.anchor)
        two.pipeline.play()
        settle(two.pipeline)
        try #require(two.events.moments == startup + [.clockStarted(by: .holdCap)])
        try #require(two.audio.enqueued.isEmpty, "no sound yet")
        let runOn = twoAnchor + CMTime(seconds: 0.1, preferredTimescale: 90_000)
        two.timeline.runOn(to: runOn)
        drain(two, rounds: 12)
        let late = two.audio.enqueued.prefix { end(of: $0) < runOn }.count
        try #require(late >= 1 && late < two.audio.enqueued.count, "some of the sound is behind the clock, and some is not")
        #expect(two.events.moments == startup + [
            .clockStarted(by: .holdCap), .skippedPackets(video: 0, audio: 0), .audioLate(count: late),
        ])
        // Said once: the clock runs on far past the sound, which goes on coming.
        two.timeline.runOn(to: twoAnchor + CMTime(seconds: 20, preferredTimescale: 90_000))
        drain(two, rounds: 6)
        #expect(two.events.events.filter(isLate).count == 1)

        // --- 3. The sound does not come: the limit opens the gate.
        let silent = try source.withAudioBehindThePicture(by: 0.5, firstAudioPES: 1, pictures: 120)
        let three = try await tuneIn(silent, live: tuning(margin: 1000), probe: probe, teardown)
        three.pipeline.play()
        settle(three.pipeline)
        try #require(three.timeline.starts == 0)
        three.time.fire(0)
        #expect(three.events.moments == startup + [.skippedPackets(video: 0, audio: 0), .clockStarted(by: .timer)])

        // --- 4. One track: there is nothing to wait for.
        let four = makeRig(live: tuning(), probe: probe, teardown)
        try four.pipeline.load(url: try fixture("vp9.webm"))
        settle(four.pipeline)
        four.pipeline.play()
        settle(four.pipeline)
        // (VP9 has no SPS to read: the route by the parameter sets says nothing about it, as for any codec but H.264.)
        #expect(four.events.moments == [
            .firstStartablePacket, .blankedFirstAccessUnit, .skippedPackets(video: 0, audio: 0), .firstPictureDecoded,
            .blankedFirstPictureFields, .firstPictureEnqueued, .clockStarted(by: .noGate),
        ])

        // --- 5. A tuning that does not skip the join does not report it. (Counter-proof: the same stream
        // with it on says so.)
        let stream = try source.withAudioBehindThePicture(by: 1.8)
        let skipping = try await tuneIn(stream, live: tuning(), probe: probe, teardown)
        let leaving = try await tuneIn(stream, live: tuning(skipsTheJoin: false), probe: probe, teardown)
        for rig in [skipping, leaving] {
            rig.pipeline.play()
            settle(rig.pipeline)
        }
        #expect(skipping.events.moments == startup + [.skippedPackets(video: 0, audio: 0), .clockStarted(by: .audio)])
        #expect(leaving.events.moments == startup + [.clockStarted(by: .audio)])

        // --- 6. A film says nothing. (Counter-proof: the same bytes, played live above, said all of it.)
        let file = try stream.write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        let film = makeRig(live: nil, probe: probe, teardown)
        try film.pipeline.load(url: file)
        settle(film.pipeline)
        film.pipeline.play()
        drain(film, rounds: 8)
        try #require(film.timeline.starts == 1 && !film.video.enqueued.isEmpty)
        #expect(film.events.events.isEmpty)

        // --- And the callback was never called under a lock: its reads of the pipeline, made from another
        // thread, all came back, once for every event of every flow above.
        let said = [one, two, three, four, skipping, leaving].map { $0.events.everything.count }.reduce(0, +)
        #expect(probe.outcomes.count == said)
        #expect(probe.outcomes.allSatisfy { $0 }, "a callback was called under a lock")
    }

    // MARK: - A film

    @Test("A film plays and pumps as before without a live tuning")
    func testAFilmPlaysAndPumpsAsBeforeWithoutLiveTuning() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let file = try TransportStreamFixture.load().write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        let rig = makeRig(live: nil, teardown)
        try rig.pipeline.load(url: file)
        settle(rig.pipeline)

        // The loop has come round with nothing to read: the video queue stands at the film's hard cap,
        // four times its depth of 6 ...
        try #require(rig.pipeline.pendingVideoFramesForTesting == 24, "the loop must have stopped at its caps")
        // ... and it did not sleep, set no timer, and has no gate or gauge, nor a lock of theirs to take.
        #expect(rig.time.sleptMilliseconds.isEmpty)
        #expect(rig.time.timerDelays.isEmpty)
        #expect(!rig.pipeline.liveMachineryForTesting.exists)
        #expect(rig.pipeline.liveMachineryForTesting.lockAcquisitions == 0)
        // The 24 pictures it holds are nobody's to read: a film reports none.
        #expect(rig.pipeline.pendingVideoBytes == 0)
        #expect(rig.pipeline.decodedFootprint == 0)

        // `play()` and `pause()` are the feed queue's, as they were: parked, they wait.
        let parked = DispatchSemaphore(value: 0)
        teardown.add { parked.signal() }
        rig.pipeline.blockFeedQueueForTesting(until: parked)
        rig.pipeline.play()
        #expect(rig.timeline.rate == 0)
        #expect(rig.pipeline.state == .paused)
        parked.signal()
        settle(rig.pipeline)
        #expect(rig.timeline.rate == 1, "the play was only waiting for the queue")
        #expect(rig.pipeline.state == .playing)
        rig.pipeline.blockFeedQueueForTesting(until: parked)
        rig.pipeline.pause()
        #expect(rig.timeline.rate == 1)
        #expect(rig.pipeline.state == .playing)
        parked.signal()
        settle(rig.pipeline)
        #expect(rig.timeline.rate == 0, "the pause was only waiting for the queue")
        #expect(rig.pipeline.state == .paused)

        // It plays on and pumps as before: still no sleep, no timer, no gate to ask.
        rig.pipeline.play()
        drain(rig, rounds: 10)
        try #require(rig.timeline.rate == 1 && rig.video.enqueued.count > 24, "the film must have been pumped")
        #expect(rig.time.sleptMilliseconds.isEmpty)
        #expect(rig.time.timerDelays.isEmpty)
        #expect(!rig.pipeline.liveMachineryForTesting.exists)
        #expect(rig.pipeline.liveMachineryForTesting.lockAcquisitions == 0)
    }

    // MARK: - Play and pause of a live source

    @Test("A live source's play and pause run on the caller's thread, in the order they were called")
    func testAPlayOfALiveSourceDoesNotWaitForTheFeedQueue() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // The stream as it is committed, sound a quarter of a second behind the picture: by the time the
        // reader has stopped at its caps the sound covers the first picture, so nothing is held.
        let file = try TransportStreamFixture.load().write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        let rig = makeRig(live: tuning(), teardown)
        try rig.pipeline.load(url: file)
        settle(rig.pipeline)
        let gate = try #require(rig.pipeline.startGateForTesting)
        let anchor = try #require(gate.snapshot.anchor)
        try #require(seconds(gate.snapshot.decodedAudioEnd - anchor) >= 0.25, "the sound must already be in hand")
        let pictures = rig.video.enqueued.count
        try #require(rig.pipeline.state == .paused && rig.timeline.starts == 0)

        // The feed queue parked, as it is inside a blocking read.
        let parked = DispatchSemaphore(value: 0)
        teardown.add { parked.signal() }
        rig.pipeline.blockFeedQueueForTesting(until: parked)

        rig.pipeline.play()
        #expect(rig.pipeline.state == .playing)
        #expect(rig.timeline.rate == 1)
        rig.pipeline.pause()
        #expect(rig.pipeline.state == .paused)
        #expect(rig.timeline.rate == 0)
        rig.pipeline.play()
        #expect(rig.pipeline.state == .playing)
        #expect(rig.timeline.rate == 1)
        // All of it on this thread: the feed queue has done nothing meanwhile, and the clock
        // saw the calls in the order they were made (the first rate 0 parked it on the first picture).
        #expect(rig.video.enqueued.count == pictures)
        #expect(rig.timeline.changes.map(\.rate) == [0, 1, 0, 1])

        // Released, nothing queued behind them undoes them.
        parked.signal()
        settle(rig.pipeline)
        #expect(rig.pipeline.state == .playing)
        #expect(rig.timeline.rate == 1)
        #expect(rig.timeline.changes.map(\.rate) == [0, 1, 0, 1])
    }

    // MARK: - The feed loop

    @Test("A live feed loop sleeps by its tuning when it has nothing to read, and reads as deep as the tuning says")
    func testALiveFeedLoopSleepsAndReadsAsItsTuningSays() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // Sound so far behind the picture that the reader has no sound to fill its audio queue with while it
        // reads the picture to the video queue's cap: the cap is what stops it.
        let file = try TransportStreamFixture.load().withAudioBehindThePicture(by: 3.5).write()
        teardown.add { try? FileManager.default.removeItem(at: file) }

        // --- The sleep is the tuning's, each time the loop comes round with nothing to read.
        for backoff in [5, 7] {
            let rig = makeRig(live: tuning(videoDepth: 3, backoff: backoff), teardown)
            try rig.pipeline.load(url: file)
            settle(rig.pipeline)
            try #require(rig.pipeline.pendingVideoFramesForTesting == 12, "the loop must have stopped at its caps")
            #expect(!rig.time.sleptMilliseconds.isEmpty, "backoff \(backoff)")
            #expect(rig.time.sleptMilliseconds.allSatisfy { $0 == backoff }, "backoff \(backoff)")
            let slept = rig.time.sleptMilliseconds.count
            drain(rig, rounds: 3)
            #expect(rig.time.sleptMilliseconds.count > slept, "backoff \(backoff): it sleeps again at every stop")
            #expect(rig.time.sleptMilliseconds.allSatisfy { $0 == backoff }, "backoff \(backoff)")
        }
        // 0, or less, does not sleep: the same loop at the same stop.
        for backoff in [0, -5] {
            let rig = makeRig(live: tuning(videoDepth: 3, backoff: backoff), teardown)
            try rig.pipeline.load(url: file)
            settle(rig.pipeline)
            try #require(rig.pipeline.pendingVideoFramesForTesting == 12, "the loop must have stopped at its caps")
            let shown = rig.video.enqueued.count
            drain(rig, rounds: 3)
            // It came round again and read on to the same stop — and did not sleep there.
            try #require(rig.video.enqueued.count > shown, "backoff \(backoff): the loop must come round again")
            try #require(rig.pipeline.pendingVideoFramesForTesting == 12, "backoff \(backoff): at the same stop")
            #expect(rig.time.sleptMilliseconds.isEmpty, "backoff \(backoff)")
        }

        // --- The depth is the tuning's and the pipeline's own: the hard cap on the queue is four times it,
        // never below one, and pipelines side by side do not share it.
        let depths = [3, 14, 1, 0, -2]
        var rigs: [Int: Rig] = [:]
        for depth in depths {
            let rig = makeRig(live: tuning(videoDepth: depth), teardown)
            try rig.pipeline.load(url: file)
            rigs[depth] = rig
        }
        for depth in depths {
            let rig = try #require(rigs[depth])
            settle(rig.pipeline)
            #expect(rig.pipeline.pendingVideoFramesForTesting == 4 * max(1, depth), "videoDepth \(depth)")
        }
    }

    // MARK: - What the pipeline holds

    @Test("The decoded pictures a live pipeline holds can be read from any thread")
    func testTheHeldPicturesAreReadableFromAnyThread() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // Forty pictures, so that the reader reaches the end and the queue only shrinks after that.
        let short = try TransportStreamFixture.load().withAudioBehindThePicture(by: 0.3, pictures: 40)
        let file = try short.write()
        teardown.add { try? FileManager.default.removeItem(at: file) }

        let rig = makeRig(live: tuning(videoDepth: 14), teardown)
        try rig.pipeline.load(url: file)
        settle(rig.pipeline)
        let frameBytes = decodedBytes(of: try #require(rig.video.enqueued.first))
        var frames = rig.pipeline.pendingVideoFramesForTesting
        try #require(frames > PixelBufferTransfer.minimumBufferCount && frameBytes > 0)
        #expect(rig.pipeline.pendingVideoBytes == frames * frameBytes)
        // More pictures than the CPU route's pool keeps allocated anyway: the pictures are the footprint.
        #expect(rig.pipeline.decodedFootprint == frames * frameBytes)

        // Readable while the feed queue is parked: the numbers do not come out of the queue.
        let parked = DispatchSemaphore(value: 0)
        teardown.add { parked.signal() }
        rig.pipeline.blockFeedQueueForTesting(until: parked)
        let pipeline = rig.pipeline
        final class Reading: @unchecked Sendable { var bytes = -1; var footprint = -1 }
        let reading = Reading()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            reading.bytes = pipeline.pendingVideoBytes
            reading.footprint = pipeline.decodedFootprint
            done.signal()
        }
        try #require(done.wait(timeout: .now() + 2) == .success, "the reading waited for the feed queue")
        #expect(reading.bytes == frames * frameBytes)
        #expect(reading.footprint == frames * frameBytes)
        parked.signal()
        settle(rig.pipeline)

        // It follows the queue: eight pictures go to the display layer at every round.
        var seen = [frames]
        while frames > 0, seen.count < 12 {
            drain(rig, rounds: 1)
            frames = rig.pipeline.pendingVideoFramesForTesting
            seen.append(frames)
            #expect(rig.pipeline.pendingVideoBytes == frames * frameBytes)
        }
        #expect(seen.first! > 0 && seen.last == 0 && seen == seen.sorted(by: >), "the queue ran empty: \(seen)")

        // Fewer pictures than the pool's floor (twelve pictures: eight at the display layer, four waiting):
        // the pool is what is allocated.
        let brief = try TransportStreamFixture.load().withAudioBehindThePicture(by: 0.3, pictures: 12).write()
        teardown.add { try? FileManager.default.removeItem(at: brief) }
        let few = makeRig(live: tuning(videoDepth: 14), teardown)
        try few.pipeline.load(url: brief)
        settle(few.pipeline)
        let fewFrames = few.pipeline.pendingVideoFramesForTesting
        try #require(fewFrames == 4)
        #expect(few.pipeline.pendingVideoBytes == fewFrames * frameBytes)
        #expect(few.pipeline.decodedFootprint == PixelBufferTransfer.minimumBufferCount * frameBytes)
        #expect(few.pipeline.decodedFootprint > few.pipeline.pendingVideoBytes)

        // A stopped pipeline holds nothing.
        few.pipeline.stop()
        #expect(few.pipeline.pendingVideoBytes == 0)
        #expect(few.pipeline.decodedFootprint == 0)
    }

    // MARK: - Play and pause during a seek of the feed queue

    @Test("A live play() or pause() that falls into a seek of the feed queue is not overwritten by it; a film's waits behind it")
    func testALivePlayOrPauseDuringARendererRecoveryIsNotOverwritten() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // A Matroska file (it seeks, and its sound is interleaved with its picture): by the time the reader
        // has stopped at its caps the sound covers the first picture, so nothing is held at `play()` and
        // the clock starts there — and a renderer recovery goes back to the same first picture, so the
        // sound still covers it.
        let file = try fixture("h264_ac3_51_20s.mkv")

        /// A pipeline that has loaded the stream — and, if `played`, has been asked to play.
        func loaded(live: Bool, played: Bool) throws -> SeekRig {
            let rig = makeSeekRig(live: live ? tuning() : nil, teardown)
            try rig.pipeline.load(url: file)
            settle(rig.pipeline)
            if played {
                rig.pipeline.play()
                settle(rig.pipeline)
                try #require(reading(of: rig) == Reading(.playing, 1), "the pipeline must be playing: \(reading(of: rig))")
            } else {
                try #require(reading(of: rig) == Reading(.paused, 0) && rig.timeline.starts == 0)
            }
            return rig
        }

        // The three places a seek of the feed queue can be at when the host's call arrives: a source that
        // refuses it, a renderer recovery that has flushed, and one that has refilled the first picture.
        for point in SeekPoint.allCases {
            let at = "(seek at \(point.rawValue))"

            // --- A live pause falls into the seek. It acts at once, and the seek's end — which read
            // "playing" when it began — must not turn it back into play and start the clock again.
            let pausing = try loaded(live: true, played: true)
            let paused = try interruptedSeek(pausing, at: point) { pausing.pipeline.pause() }
            #expect(paused.during == Reading(.paused, 0), "the pause acts at once \(at): \(paused.during)")
            #expect(paused.after == Reading(.paused, 0), "the seek undid a pause \(at): \(paused.after)")
            pausing.pipeline.play()
            #expect(reading(of: pausing) == Reading(.playing, 1), "a play after it plays \(at)")

            // --- A live play falls into the seek. It must not end as a state that says "paused" next to a
            // clock that runs (a later pause() is refused then, and the clock cannot be stopped).
            let playing = try loaded(live: true, played: false)
            let played = try interruptedSeek(playing, at: point) { playing.pipeline.play() }
            #expect(played.during == Reading(.playing, 1), "the play acts at once \(at): \(played.during)")
            #expect(played.after == Reading(.playing, 1), "the seek undid a play \(at): \(played.after)")
            playing.pipeline.pause()
            #expect(reading(of: playing) == Reading(.paused, 0), "a pause after it pauses \(at): \(reading(of: playing))")

            // --- Counter-proof: the same seek with no call in the middle leaves the state it found. The
            // seek itself does stop the clock (so the calls above did fall into a seek in flight), and
            // gives it back at its end only to a host that was playing.
            let keepsPlaying = try loaded(live: true, played: true)
            let stayedPlaying = try interruptedSeek(keepsPlaying, at: point)
            #expect(stayedPlaying.during == Reading(.playing, 0), "the seek stops the clock \(at): \(stayedPlaying.during)")
            #expect(stayedPlaying.after == Reading(.playing, 1), "a playing host's clock runs again \(at): \(stayedPlaying.after)")
            let keepsPaused = try loaded(live: true, played: false)
            let stayedPaused = try interruptedSeek(keepsPaused, at: point)
            #expect(stayedPaused.after == Reading(.paused, 0), "a seek started a clock nobody asked for \(at): \(stayedPaused.after)")
            #expect(keepsPaused.timeline.starts == 0)

            // --- Counter-proof: a film's calls are queued behind the seek on the feed queue, as before:
            // they have not happened while it stands, and the last of them stands after it.
            let filmPausing = try loaded(live: false, played: true)
            let filmPaused = try interruptedSeek(filmPausing, at: point) { filmPausing.pipeline.pause() }
            #expect(filmPaused.during == Reading(.playing, 0), "a film's pause waits for the seek \(at): \(filmPaused.during)")
            #expect(filmPaused.after == Reading(.paused, 0), "\(at): \(filmPaused.after)")
            let filmPlaying = try loaded(live: false, played: false)
            let filmPlayed = try interruptedSeek(filmPlaying, at: point) { filmPlaying.pipeline.play() }
            #expect(filmPlayed.during == Reading(.paused, 0), "a film's play waits for the seek \(at): \(filmPlayed.during)")
            #expect(filmPlayed.after == Reading(.playing, 1), "\(at): \(filmPlayed.after)")
        }

        // --- A seek that ends while the clock is held for the sound does not start it: the hold's own limit
        // does, as it would have without the seek. (The counter-proof is above: with no hold the same seek
        // gives a playing host its clock back.)
        let silent = try TransportStreamFixture.load()
            .withAudioBehindThePicture(by: 0.5, firstAudioPES: 1, pictures: 120).write()
        teardown.add { try? FileManager.default.removeItem(at: silent) }
        let limit = 400
        for point in SeekPoint.allCases {
            let at = "(seek at \(point.rawValue))"
            let held = makeSeekRig(live: tuning(margin: 1000, maxWait: limit), teardown)
            try held.pipeline.load(url: silent)
            settle(held.pipeline)
            let gate = try #require(held.pipeline.startGateForTesting)
            held.pipeline.play()
            settle(held.pipeline)
            try #require(gate.snapshot.isHolding && held.timeline.starts == 0 && held.time.timerDelays == [limit],
                         "the clock must be held for sound that does not come \(at)")
            let seek = try interruptedSeek(held, at: point)
            #expect(seek.after == Reading(.playing, 0), "a seek started a clock that is held for the sound \(at): \(seek.after)")
            #expect(held.timeline.starts == 0)
            #expect(gate.snapshot.isHolding, "the hold is still on \(at)")
            held.time.fire(0)
            #expect(reading(of: held) == Reading(.playing, 1), "the limit starts it \(at): \(reading(of: held))")
            #expect(held.timeline.starts == 1)
        }
    }

    @Test("At the end of a seek the clock runs again only when the host's last word is play and nothing holds it")
    func testTheEndOfASeekRunsTheClockOnlyForPlayAndOnlyWhenNothingHoldsIt() {
        let anchor = CMTime(value: 135_000, timescale: 90_000)
        let covering = anchor + CMTime(seconds: 1, preferredTimescale: 90_000)

        /// A gate in the phase `phase` says: not played yet, holding the clock, or with the clock started.
        func gate(_ phase: String) -> LiveStartGate {
            let gate = LiveStartGate(tuning: LiveTuning.Gate(
                marginMilliseconds: 250, maxWaitMilliseconds: 1500, holdFrames: 96, holdBytes: 1 << 30))
            gate.configure(video: true, audio: true)
            _ = gate.anchored(at: anchor) {}
            switch phase {
            case "holding": _ = gate.play(start: { _ in }, accepted: {})
            case "started":
                _ = gate.play(start: { _ in }, accepted: {})
                _ = gate.decodedAudio(end: covering) {}
            default: break
            }
            return gate
        }
        /// What a seek's end found, and whether it started the clock.
        func end(_ phase: String, playing: Bool, off: Bool = false) -> (LiveStartGate.SeekEnd, starts: Int) {
            let gate = gate(phase)
            if off { gate.deactivate() }
            var starts = 0
            return (gate.seekEnded(playing: { playing }, start: { starts += 1 }), starts)
        }

        // The clock had started and the host's last word is play: it runs again — the one case that starts it.
        let resumed = end("started", playing: true)
        #expect(resumed.0 == .resumed)
        #expect(resumed.starts == 1)
        // ... and not when the last word is a pause (the counter-proof of the case above).
        let stopped = end("started", playing: false)
        #expect(stopped.0 == .stayedStopped)
        #expect(stopped.starts == 0)
        // A clock that is held for the sound is the hold's to start, played or not.
        let held = end("holding", playing: true)
        #expect(held.0 == .stillHolding)
        #expect(held.starts == 0)
        #expect(end("holding", playing: false).0 == .stayedStopped)
        #expect(end("holding", playing: false).starts == 0)
        // Never played: nothing to give back.
        for playing in [true, false] {
            let idle = end("idle", playing: playing)
            #expect(idle.0 == .stayedStopped, "playing: \(playing)")
            #expect(idle.starts == 0, "playing: \(playing)")
        }
        // A gate that is switched off does nothing, whatever the host's word was.
        for phase in ["idle", "holding", "started"] {
            let off = end(phase, playing: true, off: true)
            #expect(off.0 == .ignored, "phase \(phase)")
            #expect(off.starts == 0, "phase \(phase)")
        }
    }

    // MARK: - A gate with no first picture

    @Test("A gate with both tracks and no first picture holds, and starts the clock at the picture, never at time 0")
    func testAGateWithoutAnAnchorHoldsAndStartsTheClockAtTheAnchor() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let source = try TransportStreamFixture.load()
        // A channel entered while its sound flows and its next keyframe is still to come: 24 audio PES
        // (5.4 s of sound) before the first picture — more than the reader takes before its caps stop it
        // (96 buffers waiting and 32 at the renderer, 4.1 s). `load` ends with sound in hand and no picture.
        let soundFirst = try source.withAudioBehindThePicture(by: 0.3, leadingAudioPES: 24)
        let limit = 400

        /// A channel tuned in, whose feed queue is then parked so that nothing is read between `play()`
        /// and what the test looks at.
        func tunedIn(
            _ stream: TransportStreamFixture, live: LiveTuning
        ) async throws -> (rig: Rig, gate: LiveStartGate, parked: DispatchSemaphore) {
            let rig = try await tuneIn(stream, live: live, teardown)
            let gate = try #require(rig.pipeline.startGateForTesting)
            let parked = DispatchSemaphore(value: 0)
            teardown.add { parked.signal() }
            return (rig, gate, parked)
        }
        /// The precondition of the cases that have no first picture: sound is in hand, no picture is.
        func requireNoPictureYet(_ rig: Rig, _ gate: LiveStartGate) throws {
            try #require(gate.snapshot.anchor == nil, "load must end before the first picture")
            try #require(gate.snapshot.decodedAudioEnd.isValid && !rig.audio.enqueued.isEmpty, "the sound must be in hand")
            try #require(rig.video.enqueued.isEmpty && rig.timeline.starts == 0)
        }
        /// When the clock first ran, and where it was set to.
        func firstStart(_ rig: Rig) -> CMTime? { rig.timeline.changes.first { $0.rate > 0 }?.time }

        // --- 1. The sound in hand covers the picture when it comes: the clock stands until then, and starts at it.
        let one = try await tunedIn(soundFirst, live: tuning(maxWait: limit))
        try requireNoPictureYet(one.rig, one.gate)
        one.rig.pipeline.blockFeedQueueForTesting(until: one.parked)
        one.rig.pipeline.play()
        // Asked to play with both tracks and no picture: the state follows the host, the clock holds, the
        // limit is set — and nothing started at time 0, which the first picture would only have parked again.
        #expect(one.rig.pipeline.state == .playing)
        #expect(one.gate.snapshot.isHolding)
        #expect(one.rig.timeline.starts == 0)
        #expect(one.rig.time.timerDelays == [limit])
        one.parked.signal()
        settle(one.rig.pipeline)
        let oneAnchor = try #require(one.gate.snapshot.anchor)
        #expect(seconds(oneAnchor) > 1, "the first picture is not at time 0: a clock set there is not at the picture")
        #expect(one.rig.timeline.starts == 1)
        #expect(firstStart(one.rig) == oneAnchor, "the clock started at the first picture")
        #expect(one.rig.timeline.rate == 1)
        #expect(!one.rig.video.enqueued.isEmpty, "the picture is with the renderer")
        #expect(!one.gate.snapshot.isHolding)
        // The start is reported the moment the picture anchors the clock: before it is with the display layer.
        #expect(one.rig.events.moments == [
            .firstStartablePacket, .blankedFirstAccessUnit, .blankedRoutedByParameterSets, .skippedPackets(video: 0, audio: 0), .firstPictureDecoded,
            .blankedFirstPictureFields, .clockStarted(by: .audio), .firstPictureEnqueued,
        ])
        one.rig.time.fire(0)
        #expect(one.rig.timeline.starts == 1, "the limit finds the gate open")

        // --- 2. The limit runs out before the picture: there is nothing to start the clock on, so it waits
        // for the picture — with the limit remembered — and starts at it. (The sound can never cover the
        // picture here: the margin is a minute.)
        let two = try await tunedIn(soundFirst, live: tuning(margin: 60_000, maxWait: limit))
        try requireNoPictureYet(two.rig, two.gate)
        two.rig.pipeline.blockFeedQueueForTesting(until: two.parked)
        two.rig.pipeline.play()
        try #require(two.rig.time.timerDelays == [limit] && two.gate.snapshot.isHolding)
        two.rig.time.fire(0)
        #expect(two.rig.timeline.starts == 0, "a limit that ran out with no picture started the clock")
        #expect(two.gate.snapshot.isHolding, "the hold goes on")
        #expect(two.rig.events.events.filter(isClockStart).isEmpty)
        two.parked.signal()
        settle(two.rig.pipeline)
        let twoAnchor = try #require(two.gate.snapshot.anchor)
        #expect(two.rig.timeline.starts == 1)
        #expect(firstStart(two.rig) == twoAnchor, "the clock started at the first picture")
        #expect(two.rig.timeline.rate == 1)
        #expect(!two.rig.video.enqueued.isEmpty)
        #expect(two.rig.events.moments == [
            .firstStartablePacket, .blankedFirstAccessUnit, .blankedRoutedByParameterSets, .skippedPackets(video: 0, audio: 0), .firstPictureDecoded,
            .blankedFirstPictureFields, .clockStarted(by: .timer), .firstPictureEnqueued,
        ])

        // --- 3. A pause ends the hold, and the limit that had run out goes with it: the next play is a new
        // hold with a new limit, which the picture does not find run out.
        let three = try await tunedIn(soundFirst, live: tuning(margin: 60_000, maxWait: limit))
        try requireNoPictureYet(three.rig, three.gate)
        three.rig.pipeline.blockFeedQueueForTesting(until: three.parked)
        three.rig.pipeline.play()
        try #require(three.rig.time.timerDelays == [limit])
        three.rig.time.fire(0)
        three.rig.pipeline.pause()
        #expect(three.rig.pipeline.state == .paused)
        #expect(!three.gate.snapshot.isHolding)
        three.rig.pipeline.play()
        #expect(three.gate.snapshot.isHolding)
        #expect(three.rig.time.timerDelays == [limit, limit])
        three.parked.signal()
        settle(three.rig.pipeline)
        let threeAnchor = try #require(three.gate.snapshot.anchor)
        #expect(three.rig.timeline.starts == 0, "the picture found the limit of a hold that a pause had ended")
        #expect(three.gate.snapshot.isHolding)
        three.rig.time.fire(0)
        #expect(three.rig.timeline.starts == 0, "the first hold's limit is not the second's")
        three.rig.time.fire(1)
        #expect(three.rig.timeline.starts == 1)
        #expect(firstStart(three.rig) == threeAnchor)

        // --- Counter-proof: the same limit, with the first picture in hand when `play()` comes, starts
        // the clock at once, at that picture — it is the missing picture that made the hold wait.
        let four = try await tunedIn(try source.withAudioBehindThePicture(by: 1.8), live: tuning(margin: 60_000, maxWait: limit))
        let fourAnchor = try #require(four.gate.snapshot.anchor, "this stream has its first picture when play() comes")
        try #require(!four.rig.video.enqueued.isEmpty)
        four.rig.pipeline.play()
        settle(four.rig.pipeline)
        try #require(four.gate.snapshot.isHolding && four.rig.timeline.starts == 0)
        four.rig.time.fire(0)
        #expect(four.rig.timeline.starts == 1)
        #expect(firstStart(four.rig) == fourAnchor)
        #expect(four.rig.events.events.filter(isClockStart) == [.clockStarted(by: .timer)])

        // --- Counter-proof: a source without a sound track has nothing to wait for and starts at once.
        let silent = makeRig(live: tuning(), teardown)
        try silent.pipeline.load(url: try fixture("vp9.webm"))
        settle(silent.pipeline)
        let silentGate = try #require(silent.pipeline.startGateForTesting)
        try #require(silentGate.snapshot.anchor != nil && silent.timeline.starts == 0)
        silent.pipeline.play()
        settle(silent.pipeline)
        #expect(silent.timeline.starts == 1)
        #expect(silent.events.events.filter(isClockStart) == [.clockStarted(by: .noGate)])
    }

    // MARK: - The edges of the gate

    @Test("Sound that reaches the margin past the first picture opens the gate, by every route; one tick less does not")
    func testTheGateOpensWhenTheSoundCoversThePictureByExactlyTheMargin() {
        let gateTuning = LiveTuning.Gate(marginMilliseconds: 250, maxWaitMilliseconds: 1500, holdFrames: 96, holdBytes: 1 << 30)
        let anchor = CMTime(value: 135_000, timescale: 90_000)             // 1.5 s
        let edge = anchor + CMTime(value: 250, timescale: 1000)            // the margin past it
        let tick = CMTime(value: 1, timescale: 90_000)

        /// The three orders in which the facts reach the gate: the sound while the clock is held, the first
        /// picture while the clock is held, and `play()` with both in hand.
        enum Route: String, CaseIterable { case soundWhileHolding, pictureWhileHolding, playWithBoth }
        /// What the gate did, the sound ending at `end`.
        func run(_ route: Route, soundEndsAt end: CMTime) -> (opener: GateOpener?, holding: Bool, starts: Int) {
            let gate = LiveStartGate(tuning: gateTuning)
            gate.configure(video: true, audio: true)
            var starts = 0
            var opener: GateOpener?
            switch route {
            case .soundWhileHolding:
                _ = gate.anchored(at: anchor) { starts += 1 }
                _ = gate.play(start: { _ in starts += 1 }, accepted: {})
                opener = gate.decodedAudio(end: end) { starts += 1 }
            case .pictureWhileHolding:
                _ = gate.play(start: { _ in starts += 1 }, accepted: {})
                _ = gate.decodedAudio(end: end) { starts += 1 }
                opener = gate.anchored(at: anchor) { starts += 1 }
            case .playWithBoth:
                _ = gate.anchored(at: anchor) { starts += 1 }
                _ = gate.decodedAudio(end: end) { starts += 1 }
                if case .started(let by) = gate.play(start: { _ in starts += 1 }, accepted: {}) { opener = by }
            }
            return (opener, gate.snapshot.isHolding, starts)
        }

        for route in Route.allCases {
            // One tick short of the margin: the gate holds (the precondition of the line below: it does hold).
            let short = run(route, soundEndsAt: edge - tick)
            #expect(short.opener == nil, "\(route.rawValue): sound short of the margin opened the gate")
            #expect(short.holding, "\(route.rawValue)")
            #expect(short.starts == 0, "\(route.rawValue)")
            // Exactly the margin: that is covered.
            let exact = run(route, soundEndsAt: edge)
            #expect(exact.opener == .audio, "\(route.rawValue): sound at exactly the margin did not open the gate")
            #expect(!exact.holding, "\(route.rawValue)")
            #expect(exact.starts == 1, "\(route.rawValue)")
        }
    }

    @Test("A gate that was switched off starts no clock, reports no start, and is switched off, not opened")
    func testAGateThatWasSwitchedOffStartsNoClockAndIsNotOpened() async throws {
        let teardown = Teardown()
        defer { teardown.run() }

        // --- The gate: the same call reaches a gate that is on and a gate that was switched off while it held.
        let anchor = CMTime(value: 135_000, timescale: 90_000)
        let covering = anchor + CMTime(seconds: 1, preferredTimescale: 90_000)
        enum Call: String, CaseIterable { case sound, holdCap, timer, play }
        func holdingGate(off: Bool) -> LiveStartGate {
            let gate = LiveStartGate(tuning: LiveTuning.Gate(
                marginMilliseconds: 250, maxWaitMilliseconds: 1500, holdFrames: 96, holdBytes: 1 << 30))
            gate.configure(video: true, audio: true)
            _ = gate.anchored(at: anchor) {}
            _ = gate.play(start: { _ in }, accepted: {})
            if off { gate.deactivate() }
            return gate
        }
        /// What the call opened, and how often a clock was started by it.
        func drive(_ call: Call, on gate: LiveStartGate) -> (opener: GateOpener?, starts: Int, accepted: Bool) {
            var starts = 0
            var accepted = false
            var opener: GateOpener?
            switch call {
            case .sound:
                opener = gate.decodedAudio(end: covering) { starts += 1 }
            case .holdCap:
                if case .opened(let by) = gate.hold(roomLeft: false, start: { starts += 1 }) { opener = by }
            case .timer:
                opener = gate.timerFired(generation: 1) { starts += 1 }
            case .play:
                // A `play()` is the host's: a gate that is off accepts nothing, and so changes nothing.
                // (On a gate that holds, a second play finds the hold already on.)
                let outcome = gate.play(start: { _ in starts += 1 }, accepted: { accepted = true })
                #expect(outcome == (accepted ? .stillHolding : .ignored))
            }
            return (opener, starts, accepted)
        }
        for call in Call.allCases {
            let on = holdingGate(off: false)
            let off = holdingGate(off: true)
            try #require(on.snapshot.isHolding && off.snapshot.isHolding)
            let opened = drive(call, on: on)
            let ignored = drive(call, on: off)
            if call == .play {
                // The counter-proof is the host's call that is accepted while the gate is on.
                #expect(opened.accepted, "\(call.rawValue): a gate that is on accepts the host's play")
                #expect(!ignored.accepted, "\(call.rawValue): a gate that is off accepted the host's play")
            } else {
                #expect(opened.opener != nil && opened.starts == 1, "\(call.rawValue): the gate that was left on is opened by this call")
                #expect(ignored.opener == nil && ignored.starts == 0, "\(call.rawValue): a gate that was switched off was opened")
            }
            // Off is not open: the gate never moved on from the hold it was in.
            #expect(off.snapshot.isHolding, "\(call.rawValue)")
        }

        // --- The pipeline: the limit of a hold runs out after `stop()`. (Counter-proof: before it, it starts
        // the clock and says so.)
        let silent = try TransportStreamFixture.load().withAudioBehindThePicture(by: 0.5, firstAudioPES: 1, pictures: 120)
        let limit = 400
        for stopped in [false, true] {
            let rig = try await tuneIn(silent, live: tuning(margin: 1000, maxWait: limit), teardown)
            let gate = try #require(rig.pipeline.startGateForTesting)
            rig.pipeline.play()
            settle(rig.pipeline)
            try #require(gate.snapshot.isHolding && rig.time.timerDelays == [limit] && rig.timeline.starts == 0)
            if stopped { rig.pipeline.stop() }
            rig.time.fire(0)
            if stopped {
                #expect(rig.timeline.starts == 0, "the limit of a stopped pipeline started its clock")
                #expect(!rig.events.events.contains(where: isClockStart), "a stopped pipeline reported a start")
                #expect(gate.snapshot.isHolding, "stopped is not opened")
            } else {
                #expect(rig.timeline.starts == 1)
                #expect(rig.events.events.filter(isClockStart) == [.clockStarted(by: .timer)])
            }
        }
    }

    // MARK: - The join

    @Test("A join that gives up is reported with what it cost, once, before the stream fails; one that succeeds is reported as before")
    func testTheJoinIsReportedWhenTheAudioJoinGivesUp() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        func isJoin(_ event: LiveEvent) -> Bool { if case .skippedPackets = event { return true } else { return false } }

        /// A live pipeline on the fixture with the audio blocks `torn` damaged, its renderers playing out
        /// and asking for more until the feed loop has read far enough into the stream (the 65th audio
        /// block is 2 s in) — or has failed.
        func play(torn: Range<Int>) throws -> Rig {
            let file = try tornAC3File(blocks: torn)
            teardown.add { try? FileManager.default.removeItem(at: file) }
            let rig = makeRig(live: tuning(), teardown)
            // A load that ends in the failure is the test's data, not a failure of the test: the state says so.
            try? rig.pipeline.load(url: file)
            settle(rig.pipeline)
            for _ in 0..<60 where rig.pipeline.state != .failed { drain(rig, rounds: 1) }
            return rig
        }

        // --- The audio never lets itself be joined: 70 blocks in a row are rejected, the join gives up at its
        // bound (64 dropped) and the 65th is the error. The host is told what the join cost before it fails.
        let hopeless = try play(torn: 0..<70)
        #expect(hopeless.pipeline.state == .failed, "audio that is never accepted played on")
        #expect(hopeless.pipeline.skippedPackets.audio == 64)
        #expect(hopeless.events.events.filter(isJoin) == [.skippedPackets(video: 0, audio: 64)])

        // --- Counter-proof: a join that succeeds after one rejected block is reported once, at the first
        // sound, and the stream plays on.
        let joined = try play(torn: 0..<1)
        #expect(joined.pipeline.state != .failed, "\(String(describing: joined.pipeline.failureError))")
        #expect(joined.events.events.filter(isJoin) == [.skippedPackets(video: 0, audio: 1)])

        // --- Counter-proof: a torn block long after the sound has started is not a join that gave up either:
        // the join was reported once, when the sound began, and nothing that follows adds to it. (Until 1.7.9
        // this ended the stream; now a live stream throws the block away and counts it apart - the bound of
        // that, a film and the join itself are in `LiveInputTests`.)
        let late = try play(torn: 10..<11)
        #expect(late.pipeline.state != .failed, "\(String(describing: late.pipeline.failureError))")
        #expect(late.pipeline.liveCounters.discardedAudioPackets == 1, "the block after the sound had started is counted as thrown away")
        #expect(late.events.events.filter(isJoin) == [.skippedPackets(video: 0, audio: 0)])
    }

    // MARK: - The tuning

    @Test("The live tuning carries the probe's measured values in its new fields")
    func testTheLiveTuningCarriesTheMeasuredValuesOfItsNewFields() {
        let measured = LiveTuning()
        #expect(measured == LiveTuning.measured)
        #expect(measured.pumpBackoffMilliseconds == 5)
        #expect(measured.videoDepth == 14)
        #expect(measured.gate == LiveTuning.Gate(
            marginMilliseconds: 250, maxWaitMilliseconds: 1500, holdFrames: 96, holdBytes: 128 << 20))
        #expect(measured.gate == LiveTuning.Gate())
        // Each field is part of the value.
        #expect(LiveTuning(pumpBackoffMilliseconds: 6) != measured)
        #expect(LiveTuning(videoDepth: 15) != measured)
        #expect(LiveTuning(gate: LiveTuning.Gate(marginMilliseconds: 251)) != measured)
        #expect(LiveTuning(gate: LiveTuning.Gate(maxWaitMilliseconds: 1501)) != measured)
        #expect(LiveTuning(gate: LiveTuning.Gate(holdFrames: 97)) != measured)
        #expect(LiveTuning(gate: LiveTuning.Gate(holdBytes: (128 << 20) + 1)) != measured)
    }
}
