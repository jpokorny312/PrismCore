import Testing
import Foundation
import AVFoundation
import CoreMedia
import Libavutil
import Libavformat
@testable import PrismCore

/// What libav said, as the host was told it.
private func libavTexts(_ events: [LiveEvent]) -> [String] {
    events.compactMap { event in
        if case .libavMessage(_, let text) = event { return text }
        return nil
    }
}

/// The libav log tap in a live pipeline (`SoftwarePlaybackPipeline+LibavTap.swift`), and the
/// real callback libav calls (`av_vlog`).
///
/// A pipeline here is given a scope on a tap of its own, with a level of its own, before it
/// loads (`libavScope`): libav's level is one number for the whole process, and other suites
/// run live pipelines next to this one, so the level and the ring of the process's tap are
/// not what these tests can look at. What they can look at is what libav's callback does with
/// the lines that come in (`LibavLogTap.withProcessCallback(routedTo:)` sends the process's
/// callback to the test's tap for the length of one test) and what the pipeline does with
/// the scope.
@Suite("libav log tap in a live pipeline", .serialized, .timeLimit(.minutes(3)))
struct LibavLogTapPipelineTests {

    // MARK: - Helpers

    private struct Rig {
        let pipeline: SoftwarePlaybackPipeline
        let video: RecordingVideoSink
        let audio: RecordingAudioSink
        let timeline: LockedTimeline
        let events: EventLog
        let tap: LibavLogTap
        let level: LibavTestLevel
        let clock: LibavTestClock
        let scope: LibavPipelineScope
    }

    /// A pipeline (live when `live` is given, a film when it is nil) with a scope of its own
    /// already in it. The pipeline's own clock is the test's (`Timing.now`).
    private func makeRig(live: LiveTuning?, onEvent: (@Sendable (LiveEvent) -> Void)? = nil) -> Rig {
        let video = RecordingVideoSink()
        let audio = RecordingAudioSink()
        let timeline = LockedTimeline()
        let events = EventLog()
        let level = LibavTestLevel()
        let tap = LibavLogTap(levels: level.control)
        let clock = LibavTestClock()
        let scope = LibavPipelineScope(tap: tap)
        let timing = SoftwarePlaybackPipeline.Timing(after: { _, _ in }, pause: { _ in }, now: clock.now)
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: timeline,
            allowHardwareDecode: false, live: live, timing: timing
        )
        pipeline.onLiveEvent = { event in
            events.record(event)
            onEvent?(event)
        }
        pipeline.libavScope = scope
        return Rig(
            pipeline: pipeline, video: video, audio: audio, timeline: timeline, events: events,
            tap: tap, level: level, clock: clock, scope: scope
        )
    }

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    /// The renderers play out what they hold and ask for more, `rounds` times - what a clock
    /// that runs does to their queues - and the feed queue is waited for each time.
    private func drain(_ rig: Rig, rounds: Int) {
        rig.pipeline.waitForFeedQueue()
        for _ in 0..<rounds {
            rig.video.playOut()
            rig.audio.playOut()
            rig.pipeline.waitForFeedQueue()
        }
    }

    // MARK: - A film

    @Test("A film's pipeline never begins a scope - libav's level, the tap and the host are left alone - and a live one does, on the same arrangement")
    func testAFilmNeverTouchesTheTap() throws {
        let filmFile = try fixture("h264_aac_30s.mkv")
        let film = makeRig(live: nil)
        try film.pipeline.load(url: filmFile)
        film.pipeline.play()
        drain(film, rounds: 5)
        let h264 = LibavTestContext("h264")
        film.tap.say(AV_LOG_ERROR, "said while a film plays", from: h264.pointer)
        drain(film, rounds: 5)
        film.pipeline.stop()
        film.pipeline.waitForFeedQueue()
        #expect(film.level.history.isEmpty, "a film moved libav's level")
        #expect(film.tap.activeScopes == 0)
        #expect(film.scope.snapshot == LibavPipelineScope.State(), "a film began its scope")
        #expect(libavTexts(film.events.everything).isEmpty, "a film was told what libav said")
        #expect(film.events.everything.isEmpty, "a film got a live event")

        // The counter-proof: the same arrangement with a live pipeline begins the scope, raises the level and
        // tells the host what was said.
        let live = makeRig(live: LiveTuning())
        let stream = try TransportStreamFixture.load()
        let streamFile = try stream.write()
        defer { try? FileManager.default.removeItem(at: streamFile) }
        try live.pipeline.load(url: streamFile)
        #expect(live.scope.snapshot.began)
        #expect(live.level.history == [AV_LOG_VERBOSE])
        #expect(live.tap.activeScopes == 1)
        live.tap.say(AV_LOG_ERROR, "said while a channel plays", from: h264.pointer)
        drain(live, rounds: 5)
        live.pipeline.stop()
        #expect(libavTexts(live.events.everything).contains("[h264] said while a channel plays"))
    }

    // MARK: - The scope's life in a live pipeline

    @Test("A live pipeline tells its host what libav said, from the feed loop, and the host's closure may log in turn")
    func testALivePipelineForwardsWhatLibavSaid() throws {
        let stream = try TransportStreamFixture.load()
        let file = try stream.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let h264 = LibavTestContext("h264")
        let nested = LibavTestRecord<String>()
        // The host's closure runs at the feed loop's own pace, outside every lock of the pipeline and the tap: a
        // closure that logs through libav (a host's logger might) must come through, and its line is kept.
        let rig = makeRig(live: LiveTuning()) { event in
            if case .libavMessage(_, let text) = event, text == "[h264] first" {
                libavLog(AV_LOG_WARNING, "from the host's closure", from: h264.pointer)
                nested.add(text)
            }
        }
        func lost() -> Bool { rig.scope.snapshot.suppressed > 0 || rig.tap.counters.droppedFull > 0 }
        var toldBeforeStop: [String] = []
        var lostBeforeStop = false
        LibavLogTap.withProcessCallback(routedTo: rig.tap) {
            do {
                try rig.pipeline.load(url: file)
                rig.pipeline.play()
                drain(rig, rounds: 2)
                // libav, from its own thread (the test's, here), in the middle of the feed loop's work.
                libavLog(AV_LOG_WARNING, "first", from: h264.pointer)
                libavLog(AV_LOG_ERROR, "second %d", from: h264.pointer, Int32(2))
                drain(rig, rounds: 4)
                toldBeforeStop = libavTexts(rig.events.everything)
                lostBeforeStop = lost()
                // Still routed: what the host's closure logs while the last words are told lands in this tap too.
                rig.pipeline.stop()
            } catch {
                Issue.record("load failed: \(error)")
            }
        }
        // libav's callback is the process's: while it is routed here, lines of decoders that other suites run at this
        // moment land in this tap too, and a pipeline tells its host only the first twelve of what it takes from the
        // ring, so they can use up the slots of this test's own lines. A line of this test the host was not told is then
        // owed to the cap or to a full ring (`lost()`), never to the forwarding; what WAS told is what the scope handed out.
        let told = libavTexts(rig.events.everything), state = rig.scope.snapshot
        #expect(told.count == state.emitted && state.emitted <= LibavPipelineScope.maxEvents, "told: \(told), scope: \(state)")
        #expect(state.suppressed == 0 || state.emitted == LibavPipelineScope.maxEvents, "lines were cut off before the cap: \(state)")
        // With nothing lost the two lines were told by the feed loop, in the order libav was given them, before the stop
        // that would have told them anyway (the real decoder says things of its own in a start's window: a re-init); with
        // something lost the feed loop still told the host something by then (a ring nobody drains is full: that is not loss).
        let firstAt = toldBeforeStop.firstIndex(of: "[h264] first"), secondAt = toldBeforeStop.firstIndex(of: "[h264] second 2")
        #expect((firstAt != nil && secondAt != nil) || (lostBeforeStop && !toldBeforeStop.isEmpty), "told: \(toldBeforeStop), scope: \(state)")
        if let firstAt, let secondAt { #expect(firstAt < secondAt, "the host was told the lines out of order: \(toldBeforeStop)") }
        #expect(nested.values == (told.contains("[h264] first") ? ["[h264] first"] : []), "the host's closure did not run")
        // The line the closure logged was kept, not lost and not deadlocked: told at the next pass or at the end.
        #expect(told.contains("[h264] from the host's closure") || lost(), "told: \(told), scope: \(state)")
        // Levels as libav put them: the events carry libav's own numbers.
        #expect(rig.events.everything.contains(.libavMessage(level: AV_LOG_ERROR, text: "[h264] second 2")) == told.contains("[h264] second 2"))
    }

    @Test("The level goes back to WARNING ten seconds after a live load on the pipeline's own clock, and not before")
    func testTheLevelGoesBackAfterTenSecondsOnThePipelinesClock() throws {
        let stream = try TransportStreamFixture.load()
        let file = try stream.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let rig = makeRig(live: LiveTuning())
        try rig.pipeline.load(url: file)
        rig.pipeline.play()
        drain(rig, rounds: 2)
        #expect(rig.level.current == AV_LOG_VERBOSE)

        rig.clock.advance(seconds: 9.9)
        drain(rig, rounds: 3)
        #expect(rig.level.current == AV_LOG_VERBOSE, "the window closed before ten seconds")
        #expect(rig.scope.snapshot.windowOpen)

        rig.clock.advance(seconds: 0.1)
        drain(rig, rounds: 3)
        #expect(rig.level.current == AV_LOG_WARNING, "the window did not close at ten seconds")
        #expect(!rig.scope.snapshot.windowOpen)
        #expect(rig.tap.activeScopes == 1, "a pipeline that is still running stopped being listened for")
        rig.pipeline.stop()
        #expect(rig.tap.activeScopes == 0)
    }

    @Test("The level goes back to WARNING when the pipeline is stopped, when it fails, and when its load fails")
    func testTheLevelGoesBackAtTeardownAndAtFailure() throws {
        let stream = try TransportStreamFixture.load()
        let file = try stream.write()
        var damaged = stream
        try damaged.breakVideoSlice(inPES: 8)
        let damagedFile = try damaged.write()
        defer { for url in [file, damagedFile] { try? FileManager.default.removeItem(at: url) } }
        let h264 = LibavTestContext("h264")

        // --- Stopped: the host calls stop() on a pipeline whose feed loop is idle. The feed queue is waited for
        // first: a stop() that comes while the pump `load` queued is still to run trips the read guard, the pump
        // fails out of its read, and fail(_:) ends the scope - then teardown() would not be what this tests.
        let stopped = makeRig(live: LiveTuning())
        try stopped.pipeline.load(url: file)
        stopped.pipeline.waitForFeedQueue()
        #expect(stopped.pipeline.state != .failed, "the precondition: nothing failed the pipeline before stop()")
        #expect(stopped.level.current == AV_LOG_VERBOSE, "the precondition: the start put libav at VERBOSE")
        stopped.tap.say(AV_LOG_ERROR, "the last words before stop", from: h264.pointer)
        stopped.pipeline.stop()
        #expect(stopped.level.current == AV_LOG_WARNING, "stop() left libav at VERBOSE")
        #expect(stopped.scope.snapshot.ended)
        #expect(stopped.tap.activeScopes == 0)
        #expect(libavTexts(stopped.events.everything) == ["[h264] the last words before stop"])
        // A second stop, and the deinit after it, change nothing.
        stopped.pipeline.stop()
        #expect(stopped.tap.activeScopes == 0)
        #expect(stopped.level.history.last == AV_LOG_WARNING)

        // --- Failed: a picture the decoder rejects, long after the load; the pipeline fails with no stop() yet.
        let failed = makeRig(live: LiveTuning())
        try failed.pipeline.load(url: damagedFile)
        #expect(failed.level.current == AV_LOG_VERBOSE)
        failed.pipeline.play()
        for _ in 0..<400 where failed.pipeline.state != .failed { drain(failed, rounds: 1) }
        #expect(failed.pipeline.state == .failed, "the damaged picture was passed over")
        #expect(failed.level.current == AV_LOG_WARNING, "a failure left libav at VERBOSE")
        #expect(failed.scope.snapshot.ended)
        #expect(failed.tap.activeScopes == 0)
        // The stop that follows the failure ends nothing a second time.
        failed.pipeline.stop()
        #expect(failed.tap.activeScopes == 0)
        #expect(failed.tap.openWindows == 0)

        // --- A load that fails: nothing was read, and the scope is over all the same.
        let missing = makeRig(live: LiveTuning())
        #expect(throws: (any Error).self) {
            try missing.pipeline.load(url: URL(fileURLWithPath: "/definitely/not/here.ts"))
        }
        #expect(missing.pipeline.state == .failed)
        #expect(missing.scope.snapshot.began && missing.scope.snapshot.ended)
        #expect(missing.level.current == AV_LOG_WARNING)
        #expect(missing.tap.activeScopes == 0)
        #expect(missing.tap.openWindows == 0)
    }

    @Test("What libav says about the picture that fails the stream reaches the host before the failure does")
    func testWhatLibavSaidAboutAFailureIsToldBeforeIt() throws {
        let stream = try TransportStreamFixture.load()
        var damaged = stream
        try damaged.breakVideoSlice(inPES: 8)
        let damagedFile = try damaged.write()
        defer { try? FileManager.default.removeItem(at: damagedFile) }

        // What the host has been told of libav's lines by the time it hears of the failure.
        let toldAtTheFailure = LibavTestRecord<Int>()
        let rig = makeRig(live: LiveTuning())
        let events = rig.events
        rig.pipeline.onStateChange = { state in
            if state == .failed { toldAtTheFailure.add(libavTexts(events.everything).count) }
        }
        // The real libav callback, routed to the test's tap: what libav itself logs while the decoder rejects the picture.
        LibavLogTap.withProcessCallback(routedTo: rig.tap) {
            do {
                try rig.pipeline.load(url: damagedFile)
                rig.pipeline.play()
                for _ in 0..<400 where rig.pipeline.state != .failed { drain(rig, rounds: 1) }
            } catch {
                Issue.record("load failed: \(error)")
            }
        }
        #expect(rig.pipeline.state == .failed)
        let told = libavTexts(rig.events.everything)
        #expect(!told.isEmpty, "libav said nothing the host could read about the failure")
        let offenders = told.filter { $0.count > LibavLogTap.maxTextBytes || $0.contains(" @ 0x") || $0.contains("://") }
        #expect(offenders.isEmpty, "told: \(told)")
        // The decoder that rejected the picture speaks as `h264`, whatever its words are in this FFmpeg.
        #expect(told.contains { $0.hasPrefix("[h264] ") }, "told: \(told)")
        // The failure came after the lines (the state change is the host's cue to look at the log).
        #expect(toldAtTheFailure.values == [told.count], "libav lines were told after the failure: \(toldAtTheFailure.values) vs \(told.count)")
        rig.pipeline.stop()
    }

    // MARK: - The real callback

    @Test("The process's tap is installed by the first live start, receives av_log on the thread that logged, and keeps what it is allowed to")
    func testTheProcessCallbackRunsOnTheThreadThatLogged() throws {
        let tap = LibavLogTap.shared
        let h264 = LibavTestContext("h264")
        let scope = LibavPipelineScope(tap: tap)
        let seen = LibavTestRecord<(text: String, thread: UInt32)>()
        tap.observer = { line, thread in seen.add((line.text, thread)) }
        scope.begin(now: { DispatchTime.now().uptimeNanoseconds })
        defer {
            _ = scope.end()
            tap.observer = nil
        }
        // The ring is the process's: what other suites' pipelines left in it must not be what fills it up.
        _ = scope.forward()
        let marker = UUID().uuidString.prefix(8)

        // On this thread: the callback runs inside the call, on it.
        let here = pthread_mach_thread_np(pthread_self())
        libavLog(AV_LOG_ERROR, "marker \(marker) here %d", from: h264.pointer, Int32(1))
        // On another thread: the callback runs on that one.
        let other = LibavTestRecord<UInt32>()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            other.add(pthread_mach_thread_np(pthread_self()))
            libavLog(AV_LOG_ERROR, "marker \(marker) there %d", from: h264.pointer, Int32(2))
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 10) == .success)

        let mine = seen.values.filter { $0.text.contains("marker \(marker)") }
        #expect(mine.map(\.text).sorted() == ["[h264] marker \(marker) here 1", "[h264] marker \(marker) there 2"])
        #expect(mine.first { $0.text.hasSuffix("here 1") }?.thread == here, "the callback did not run on the calling thread")
        #expect(mine.first { $0.text.hasSuffix("there 2") }?.thread == other.values.first)
        #expect(here != other.values.first, "the precondition: two different threads")
        // The line is what is kept: no pointer in it, whatever libav's own prefix would have said.
        #expect(mine.allSatisfy { !$0.text.contains("0x") })
    }

    @Test("A live load with nothing armed makes its scope on the process's own tap, libav's real level goes to VERBOSE, and the callback it installs hands that tap what libav says")
    func testALiveLoadRegistersWithTheProcessTap() throws {
        let stream = try TransportStreamFixture.load()
        let file = try stream.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let h264 = LibavTestContext("h264")
        let marker = "marker \(UUID().uuidString.prefix(8))"
        let seen = LibavTestRecord<String>()
        let tap = LibavLogTap.shared
        tap.observer = { line, _ in seen.add(line.text) }
        defer { tap.observer = nil }
        // The arrangement of the app: no scope put in beforehand, the pipeline's own clock, libav's own level.
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: RecordingVideoSink(), audioSink: RecordingAudioSink(), timeline: LockedTimeline(),
            allowHardwareDecode: false, live: LiveTuning()
        )
        defer { pipeline.stop() }
        #expect(pipeline.libavScope == nil, "the precondition: nothing is armed")
        try pipeline.load(url: file)
        let scope = try #require(pipeline.libavScope, "a live load did not make a scope")
        #expect(scope.snapshot.began)
        #expect(tap.activeScopes >= 1)
        // libav's real level: other suites' live pipelines come and go, and all of them go through the same count,
        // so while this start's window is open it cannot be anything else.
        #expect(av_log_get_level() == AV_LOG_VERBOSE, "the first seconds of a live start are not at VERBOSE")
        _ = scope.forward()   // the ring is the process's: make room, whatever other pipelines left in it
        libavLog(AV_LOG_WARNING, "%s", from: h264.pointer, marker)
        #expect(seen.values.contains("[h264] \(marker)"), "libav's callback did not hand the line to the process's tap: \(seen.values.suffix(5))")
    }

    @Test("Many threads logging at once never overfill the ring, never wait for each other for long, and every line is either kept or counted")
    func testManyThreadsLoggingAtOnce() {
        let level = LibavTestLevel()
        let tap = LibavLogTap(levels: level.control)
        let scope = LibavPipelineScope(tap: tap)
        scope.begin(now: LibavTestClock().now)
        let h264 = LibavTestContext("h264")
        let consumed = LibavTestRecord<Int>()
        let stop = DispatchSemaphore(value: 0)
        let consumerDone = DispatchSemaphore(value: 0)
        let longest = LibavTestRecord<Int>()

        // A consumer that drains while the producers run, as the feed loop does.
        Thread.detachNewThread {
            var lines: [LibavLogLine] = []
            var total = 0
            while stop.wait(timeout: .now() + .milliseconds(1)) == .timedOut {
                tap.drain(into: &lines)
                total += lines.count
                longest.add(tap.pending.count)
            }
            tap.drain(into: &lines)
            total += lines.count
            consumed.add(total)
            consumerDone.signal()
        }

        let threads = 8
        let perThread = 500
        DispatchQueue.concurrentPerform(iterations: threads) { thread in
            for number in 0..<perThread {
                tap.say(number % 3 == 0 ? AV_LOG_ERROR : AV_LOG_WARNING, "thread %d line %d", from: h264.pointer, Int32(thread), Int32(number))
            }
        }
        stop.signal()
        #expect(consumerDone.wait(timeout: .now() + 20) == .success, "the ring's lock was never let go")
        let counters = tap.counters
        #expect(counters.formatted == threads * perThread)
        #expect(counters.kept + counters.droppedFull == threads * perThread, "a line was lost without being counted")
        #expect(consumed.values == [counters.kept], "a kept line was never taken out")
        #expect((longest.values.max() ?? 0) <= LibavLogTap.ringCapacity)
        #expect(tap.pending.isEmpty)
    }

    @Test("A callback that is called from inside the callback (a probe that logs, a host closure that logs) is not a deadlock, and both lines are kept")
    func testReentrancy() {
        let level = LibavTestLevel()
        let tap = LibavLogTap(levels: level.control)
        let scope = LibavPipelineScope(tap: tap)
        scope.begin(now: LibavTestClock().now)
        let h264 = LibavTestContext("h264")
        let probeRuns = LibavTestRecord<Int>()
        // This test's own lines are the ones said on its own thread. While the process's
        // callback is routed here, a decoder of another suite on another thread can say
        // a line too (seen: "[h264] no frame!"); such a line is ignored, never counted.
        let ownThread = pthread_mach_thread_np(pthread_self())
        let ownLines = LibavTestRecord<LibavLogLine>()
        tap.observer = { line, thread in if thread == ownThread { ownLines.add(line) } }
        func ownPending() -> [LibavLogLine] { tap.pending.filter { ownLines.values.contains($0) } }

        // A probe inside the callback, after the line is formatted: logs through libav's callback, which is this tap.
        LibavLogTap.withProcessCallback(routedTo: tap) {
            tap.reentrancyProbe = {
                guard pthread_mach_thread_np(pthread_self()) == ownThread else { return }
                guard probeRuns.values.isEmpty else { return }
                probeRuns.add(1)
                libavLog(AV_LOG_WARNING, "from inside the callback", from: h264.pointer)
            }
            libavLog(AV_LOG_WARNING, "the outer line", from: h264.pointer)
            tap.reentrancyProbe = nil
        }
        // Both were kept, the inner one first (it finished first), and nothing is left locked.
        #expect(ownPending().map(\.text) == ["[h264] from inside the callback", "[h264] the outer line"])
        #expect(ownLines.values.count == 2)
        // Foreign lines can only raise the tap-wide count, never lower it.
        #expect(tap.counters.formatted >= ownLines.values.count)
        #expect(tap.activeScopes == 1)
        let ownTexts = Set(ownLines.values.map(\.text))

        // The consumer's side: forwarding with a closure that logs - the closure is called with no lock held.
        let told = LibavTestRecord<String>()
        let outcome = scope.forward()
        for event in outcome {
            if case .libavMessage(_, let text) = event, ownTexts.contains(text) {
                // What the pipeline's closure does with each event: log, which takes the tap's lock.
                tap.say(AV_LOG_WARNING, "reply to %s", from: h264.pointer, text)
                told.add(text)
            }
        }
        #expect(told.values.count == 2)
        #expect(ownPending().count == 2)
        tap.observer = nil
        _ = scope.end()
    }
}
