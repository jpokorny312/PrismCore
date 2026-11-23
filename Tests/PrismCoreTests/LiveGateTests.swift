import Testing
import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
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
    var events: [LiveEvent] { lock.withLock { stored } }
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
final class CallbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var finished: [Bool] = []

    func read(_ reads: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            reads()
            done.signal()
        }
        let ok = done.wait(timeout: .now() + 2) == .success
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
    private func makeRig(
        live: LiveTuning?, timing: SoftwarePlaybackPipeline.Timing? = nil, probe: CallbackProbe? = nil,
        _ teardown: Teardown
    ) -> Rig {
        let video = RecordingVideoSink()
        let audio = RecordingAudioSink()
        let timeline = LockedTimeline()
        let events = EventLog()
        let time = ManualTiming()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: timeline,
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
        probe: CallbackProbe? = nil, _ teardown: Teardown
    ) async throws -> Rig {
        let url = try await relay(of: stream, teardown)
        let probed = try await SourceProbe.openDetached(url: url, live: live)
        let rig = makeRig(live: live, timing: timing, probe: probe, teardown)
        try rig.pipeline.load(probed: probed)
        settle(rig.pipeline)
        return rig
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

    // MARK: - The clock waits for the sound

    @Test("A live clock waits for sound that covers its first picture; a film's starts at once")
    func testTheClockWaitsForAudioThatCoversTheFirstPicture() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // A channel's sound comes later in the stream than the picture of its own time: here 1.8 s.
        let stream = try TransportStreamFixture.load().withAudioBehindThePicture(by: 1.8)

        // --- A live channel, with two margins
        for marginMilliseconds in [250, 1000] {
            let rig = try await tuneIn(stream, live: tuning(margin: marginMilliseconds), teardown)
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
        let sound = try await tuneIn(lagged, live: tuning(margin: 250, maxWait: limit), teardown)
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

    // MARK: - The hold cap

    @Test("The gate opens when the held pictures reach their cap, frames or bytes, and not below it")
    func testTheGateOpensWhenTheHeldPicturesReachTheirCap() async throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // Sound three seconds behind the picture: far enough that more pictures are held before it than the caps
        // below — and the caps are above what the reader has queued before `play()` (16 pictures at this tuning's
        // depth, 24 at a film's), so it is the hold that crosses them.
        let stream = try TransportStreamFixture.load().withAudioBehindThePicture(by: 3.0)

        /// A channel asked to play: how many pictures it held when it was done, whether it had sound, how
        /// often its clock started, and what one decoded picture is in bytes.
        func play(_ live: LiveTuning) async throws -> (pictures: Int, sound: Bool, starts: Int, frameBytes: Int) {
            let rig = try await tuneIn(stream, live: live, teardown)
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
        let startup: [LiveEvent] = [.firstStartablePacket, .firstPictureDecoded, .firstPictureEnqueued]
        func isLate(_ event: LiveEvent) -> Bool { if case .audioLate = event { return true } else { return false } }

        // --- 1. A channel joined mid-GOP, its first audio frame torn, its sound behind the picture: the
        // clock waits, the join is reported when both streams are over it, and the sound opens the gate.
        var join = try source.joined(picturesBeforeKeyframe: 6).stream
        try join.tearAudioFrame(inPES: 0)
        let one = try await tuneIn(try join.withAudioBehindThePicture(by: 1.5), live: tuning(), probe: probe, teardown)
        one.pipeline.play()
        settle(one.pipeline)
        let first = startup + [.skippedPackets(video: 6, audio: 1), .clockStarted(by: .audio)]
        #expect(one.events.events == first)
        // Once each: the stream goes on, the clock is paused and played, and nothing is said again.
        one.pipeline.pause()
        one.pipeline.play()
        drain(one, rounds: 6)
        #expect(one.events.events == first)

        // --- 2. No sound by the time 20 pictures are held: the cap opens the gate, the clock runs on, the
        // sound that comes is behind it — and the host is told how many buffers were, once.
        let intact = try source.withAudioBehindThePicture(by: 2.0)
        let two = try await tuneIn(intact, live: tuning(holdFrames: 20), probe: probe, teardown)
        let twoGate = try #require(two.pipeline.startGateForTesting)
        let twoAnchor = try #require(twoGate.snapshot.anchor)
        two.pipeline.play()
        settle(two.pipeline)
        try #require(two.events.events == startup + [.clockStarted(by: .holdCap)])
        try #require(two.audio.enqueued.isEmpty, "no sound yet")
        let runOn = twoAnchor + CMTime(seconds: 0.1, preferredTimescale: 90_000)
        two.timeline.runOn(to: runOn)
        drain(two, rounds: 12)
        let late = two.audio.enqueued.prefix { end(of: $0) < runOn }.count
        try #require(late >= 1 && late < two.audio.enqueued.count, "some of the sound is behind the clock, and some is not")
        #expect(two.events.events == startup + [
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
        #expect(three.events.events == startup + [.skippedPackets(video: 0, audio: 0), .clockStarted(by: .timer)])

        // --- 4. One track: there is nothing to wait for.
        let four = makeRig(live: tuning(), probe: probe, teardown)
        try four.pipeline.load(url: try fixture("vp9.webm"))
        settle(four.pipeline)
        four.pipeline.play()
        settle(four.pipeline)
        #expect(four.events.events == [
            .firstStartablePacket, .skippedPackets(video: 0, audio: 0), .firstPictureDecoded, .firstPictureEnqueued,
            .clockStarted(by: .noGate),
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
        #expect(skipping.events.events == startup + [.skippedPackets(video: 0, audio: 0), .clockStarted(by: .audio)])
        #expect(leaving.events.events == startup + [.clockStarted(by: .audio)])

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
        let said = [one, two, three, four, skipping, leaving].map { $0.events.events.count }.reduce(0, +)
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
