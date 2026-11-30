import Testing
import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Libavcodec
import Libavformat
@testable import PrismCore

/// The live pump's **set-aside pictures** (`DeferredVideoQueue`): a picture packet
/// that is read while the decoded pictures are at their cap waits compressed, in
/// order, so that the reader can go on to the sound that sits behind the picture in a
/// channel's multiplex - and, while the start gate holds the clock, the pictures past
/// the gate's cap wait the same way, so that the clock starts by the sound and not by
/// the cap.
///
/// The sources are transport streams made out of the committed `h264_ac3_30s.ts`
/// (`TransportStreamFixture.withAudioBehindThePicture`, `withPictureRate`), written to a
/// file at test time. A claim about a pipeline *with* the queue has its
/// counter-proof in the same test: the same stream with the queue switched off
/// (`DeferredVideoQueue.Settings.off`), which does what the pump did before it.
///
/// What the numbers stand for: a 1080i picture is 3.1 MB decoded and the gate's cap is
/// 128 MiB, so 43 pictures, which is 0.86 s at 50 a second. The fixture's pictures are
/// 320x192, so the caps below are set in *this stream's own pictures* and its pictures
/// are timed for 50 a second (`withPictureRate`): the sound being "1.3 s behind" is 65
/// pictures in front of a cap of 43 and the renderer's 8, as the 0.74 to 0.9 s of a
/// channel are in front of the cap of the app's own display layer.
@Suite("Pictures set aside by the live pump", .serialized)
struct PumpDeferralTests {

    // MARK: - Helpers

    private struct Rig {
        let pipeline: SoftwarePlaybackPipeline
        let video: ParkingVideoSink
        let audio: RecordingAudioSink
        let timeline: LockedTimeline
        let events: EventLog
        let time: ManualTiming
        let ledger: PacketLedger
    }

    /// - Parameters:
    ///   - deferral: the set-aside queue's settings; `nil` is the default bounds counting
    ///     through `ledger`.
    ///   - maxPendingVideoBytes: the decoded pictures' byte cap, when a test makes it tiny.
    ///   - parked: the feed queue is parked when `load` is over (`ParkingVideoSink`).
    private func makeRig(
        live: LiveTuning?, deferral: DeferredVideoQueue.Settings? = nil, ledger: PacketLedger = PacketLedger(),
        maxPendingVideoBytes: Int? = nil, parked: Bool = false, _ teardown: Teardown
    ) -> Rig {
        var pacing = SoftwarePlaybackPipeline.Pacing()
        pacing.deferredVideo = deferral ?? ledger.settings()
        if let maxPendingVideoBytes { pacing.maxPendingVideoBytes = maxPendingVideoBytes }
        let video = ParkingVideoSink(parksTheFeedQueue: parked)
        let audio = RecordingAudioSink()
        let timeline = LockedTimeline()
        let events = EventLog()
        let time = ManualTiming()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: timeline, pacing: pacing,
            allowHardwareDecode: false, live: live, timing: time.timing
        )
        pipeline.onLiveEvent = { event in events.record(event) }
        teardown.add { pipeline.stop() }
        // Runs first: a parked feed queue would keep `stop()` waiting.
        teardown.add { video.unpark() }
        return Rig(pipeline: pipeline, video: video, audio: audio, timeline: timeline, events: events,
                   time: time, ledger: ledger)
    }

    /// The channel's tuning with what a test of the pump has to set: an analysis long
    /// enough to see sound that comes this late in the stream, a video queue of 4 (a
    /// hard cap of 16 pictures), and everything the test is not about at a value that
    /// cannot decide it.
    private func tuning(
        videoDepth: Int = 4, margin: Int = 250, maxWait: Int = 1500,
        holdFrames: Int = 10_000, holdBytes: Int = 1 << 40
    ) -> LiveTuning {
        LiveTuning(
            analyzeDurationMicroseconds: 8_000_000,
            pumpBackoffMilliseconds: 5,
            gate: LiveTuning.Gate(
                marginMilliseconds: margin, maxWaitMilliseconds: maxWait,
                holdFrames: holdFrames, holdBytes: holdBytes
            ),
            videoDepth: videoDepth,
            skipUndecodableBeforeFirstKeyframe: true
        )
    }

    /// The feed queue has done what it was given - and what that work gave it in turn.
    private func settle(_ pipeline: SoftwarePlaybackPipeline) {
        pipeline.waitForFeedQueue()
        pipeline.waitForFeedQueue()
    }

    /// A channel's bytes in a file, loaded by a pipeline with the channel's tuning and read as far as
    /// its caps let it (unless `parked`: then the feed queue is held still, with nothing read but the
    /// first picture, and the caller releases it with `rig.video.unpark()`). A file and not a relay
    /// on loopback: a relay needs threads of its own (a listener, a connection) next to the feed
    /// queue's, and while the whole suite runs a block put on the global queue was measured waiting
    /// 0.5 to 2.3 s for a worker (`CallbackProbe`) - a test that asks for fewer of them leaves the
    /// others their time. What these tests ask of the pump does not depend on the transport.
    private func tuneIn(
        _ stream: TransportStreamFixture, live: LiveTuning, deferral: DeferredVideoQueue.Settings? = nil,
        ledger: PacketLedger = PacketLedger(), maxPendingVideoBytes: Int? = nil, pressure: Bool = false,
        parked: Bool = false, _ teardown: Teardown
    ) throws -> Rig {
        let file = try stream.write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        let rig = makeRig(live: live, deferral: deferral, ledger: ledger,
                          maxPendingVideoBytes: maxPendingVideoBytes, parked: parked, teardown)
        if pressure { rig.pipeline.setMemoryPressureForTesting(true) }
        try rig.pipeline.load(url: file)
        if !parked { settle(rig.pipeline) }
        return rig
    }

    /// The renderers play out what they hold and ask for more, `rounds` times.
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

    /// What one decoded picture of `stream` costs, as the pipeline counts it.
    private func pictureBytes(of stream: TransportStreamFixture, _ teardown: Teardown) throws -> Int {
        let rig = try tuneIn(stream, live: tuning(), deferral: .off, teardown)
        let first = try #require(rig.video.enqueued.first, "no picture to measure")
        let bytes = decodedBytes(of: first)
        try #require(bytes > 0)
        return bytes
    }

    private func presentationTimes(_ buffers: [CMSampleBuffer]) -> [CMTime] {
        buffers.map { CMSampleBufferGetPresentationTimeStamp($0) }
    }

    private func isStrictlyIncreasing(_ times: [CMTime]) -> Bool {
        zip(times, times.dropFirst()).allSatisfy { $0 < $1 }
    }

    private func clockOpeners(_ rig: Rig) -> [GateOpener] {
        rig.events.events.compactMap { (event: LiveEvent) -> GateOpener? in
            if case .clockStarted(let opener) = event { return opener }
            return nil
        }
    }

    /// The 24-picture-a-second source, its sound `lag` seconds behind the picture of its time.
    private func channel(lag: Double, pictures: Int? = nil) throws -> TransportStreamFixture {
        try TransportStreamFixture.load().withAudioBehindThePicture(by: lag, pictures: pictures)
    }

    /// Everything a channel hands to its renderers when they play it all out, in order.
    private func playedOut(
        _ stream: TransportStreamFixture, deferral: DeferredVideoQueue.Settings,
        ledger: PacketLedger = PacketLedger(), maxPendingVideoBytes: Int? = nil, _ teardown: Teardown
    ) throws -> (pictures: [CMTime], sound: [CMTime], rig: Rig) {
        let rig = try tuneIn(stream, live: tuning(), deferral: deferral, ledger: ledger,
                                   maxPendingVideoBytes: maxPendingVideoBytes, teardown)
        drain(rig, rounds: 90)
        return (presentationTimes(rig.video.enqueued), presentationTimes(rig.audio.enqueued), rig)
    }

    // MARK: - The reader reaches the sound

    @Test("The reader reads on to the sound while the decoded pictures are at their cap; with the queue off it stops there")
    func testTheReaderReachesTheSoundWhileThePicturesAreCapped() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // The sound is 2 s behind the picture: 49 pictures at 24 a second, more than the 24 the loop holds
        // (8 at the renderer and a hard cap of 16 behind them) when its caps stop it.
        let stream = try channel(lag: 2.0)

        // --- Counter-proof: with the queue off the loop stops at its caps and never sees the sound
        let off = try tuneIn(stream, live: tuning(), deferral: .off, teardown)
        try #require(!off.video.enqueued.isEmpty, "the picture must be in hand")
        try #require(off.audio.enqueued.isEmpty, "the sound must be behind the caps")
        try #require(off.pipeline.pendingVideoFramesForTesting >= 16, "the loop must have stopped at its caps")

        // --- The queue on: the pictures read on the way wait compressed, and the sound is read
        let on = try tuneIn(stream, live: tuning(), teardown)
        let held = on.pipeline.pendingVideoFramesForTesting
        let aside = on.pipeline.deferredVideoForTesting
        #expect(!on.audio.enqueued.isEmpty, "the sound was never reached")
        #expect(held >= 16 && held <= 18, "the decoded pictures are at their cap, not past it: \(held)")
        #expect(aside.count > 0, "the pictures read past the cap are set aside")
        #expect(aside.bytes > 0)
        #expect(on.ledger.living == aside.count, "every copy is either held or freed")
    }

    @Test("The reader passes the pictures' cap only while the sound wants more: with the sound at its cap too it reads nothing, and it reads on once the sound is played out")
    func testTheReaderPassesThePictureCapOnlyWhileTheSoundWantsMore() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // The sound 0.8 s behind its picture, as on the channel that hung, and the decoded pictures capped at
        // three, one under the video queue's depth of 4. The cap is the bytes': a picture that costs a lot
        // (a 4K one) reaches it before the depth does, so the picture queue is full and still "wants more",
        // and the loop gets to the line that asks whether the reader may pass the cap. (Capped by their
        // depth, the pictures would stop a reader whose sound is full one line earlier, and nothing would
        // be asked here.) With the sound full as well, the sound is the one thing left that can say no.
        let stream = try channel(lag: 0.8)
        let frameBytes = try pictureBytes(of: stream, teardown)
        let cap = 3 * frameBytes
        let ledger = PacketLedger()
        let rig = try tuneIn(stream, live: tuning(), ledger: ledger, maxPendingVideoBytes: cap, teardown)
        let pipeline = rig.pipeline
        // The queue's own bounds, the defaults the rig gave it.
        let seconds = DeferredVideoQueue.Settings().maxSpanSeconds
        let bytes = DeferredVideoQueue.Settings().maxBytes

        // --- 1. The pictures are at their cap and the sound is at its cap: the reader stands.
        let standing = pipeline.deferredVideoForTesting
        try #require(pipeline.pendingVideoBytes >= cap, "the decoded pictures are not at their cap")
        try #require(pipeline.pendingVideoFramesForTesting < 4, "the picture queue is full by its depth: the line is never reached")
        try #require(standing.count > 0, "no picture was set aside: the reader never passed the cap on its way to the sound")
        try #require(rig.audio.queued.count == rig.audio.capacity, "the sound did not fill its renderer")
        // The queue had room - its bound is not what stopped the reader ...
        #expect(standing.spanSeconds < seconds && standing.bytes < bytes,
                "the queue's own bound stopped the reader, not the sound: \(standing)")
        // ... and the reader was never held by the pictures' cap while the sound wanted more.
        #expect(pipeline.liveCounters.heldByVideoCap == 0 && pipeline.liveCounters.deferredLimitHit == 0)

        // --- 2. The pictures are played out and the loop decodes from the queue - and still reads
        // nothing: the sound is as full as it was. Only the picture renderer is played out.
        let copiesWhenStanding = ledger.copies
        let freesWhenStanding = ledger.frees
        let picturesBefore = rig.video.enqueued.count
        let soundBefore = rig.audio.enqueued.count
        for _ in 0..<4 { rig.video.playOut() }
        settle(pipeline)
        try #require(rig.video.enqueued.count > picturesBefore, "the picture renderer was not refilled: the loop did not run")
        try #require(ledger.frees > freesWhenStanding, "nothing was decoded from the queue: the loop did not run")
        try #require(rig.audio.enqueued.count == soundBefore, "the sound moved while only the pictures were played out")
        #expect(ledger.copies == copiesWhenStanding,
                "the reader passed the pictures' cap with the sound at its cap: \(ledger.copies - copiesWhenStanding) more pictures were set aside")

        // --- 3. The lift: the sound is played out, wants more again, and the reader passes the cap again -
        // the pictures it reads on the way wait compressed - and stands once more at the sound's cap.
        rig.audio.playOut()
        settle(pipeline)
        let after = pipeline.deferredVideoForTesting
        #expect(rig.audio.enqueued.count > soundBefore, "the sound was not read")
        #expect(ledger.copies > copiesWhenStanding, "the reader did not pass the pictures' cap although the sound wanted more")
        #expect(rig.audio.queued.count == rig.audio.capacity, "the reader did not go on until the sound was full again")
        #expect(after.spanSeconds < seconds && after.bytes < bytes,
                "the queue's own bound stopped the reader this time, not the sound: \(after)")
        #expect(ledger.living == after.count, "every copy is either held or freed")
        #expect(pipeline.liveCounters.heldByVideoCap == 0 && pipeline.liveCounters.deferredLimitHit == 0)
        #expect(pipeline.state != .failed, "failed: \(String(describing: pipeline.failureError))")
    }

    // MARK: - The counters of what is set aside

    /// The three numbers of the pictures set aside, in the order of `LiveCounters`.
    private func setAside(_ counted: LiveCounters) -> [Int] {
        [counted.deferredPackets, counted.deferredPeakKiB, counted.deferredPeakMilliseconds]
    }

    @Test("The pictures set aside are counted once each; the queue's peaks cover the window a read closes, the next window opens at the level the queue stands at, and a release brings that level to zero")
    func testThePicturesSetAsideAreCountedWithThePeaksOfTheQueue() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // The channel of the test above: the sound 0.8 s behind its picture and the decoded pictures capped
        // at three (by their bytes), so every picture the reader reads on its way to the sound - and
        // after it, while the sound wants more - waits compressed. No renderer is played out until a step says so.
        let stream = try channel(lag: 0.8)
        let frameBytes = try pictureBytes(of: stream, teardown)
        let ledger = PacketLedger()
        let rig = try tuneIn(stream, live: tuning(), ledger: ledger, maxPendingVideoBytes: 3 * frameBytes, teardown)
        let pipeline = rig.pipeline
        /// What the three numbers must say when `packets` were set aside in a window in which the queue
        /// held at most `level`: the packets, the KiB rounded up, the milliseconds.
        func said(_ packets: Int, _ level: (count: Int, bytes: Int, spanSeconds: Double)) -> [Int] {
            [packets, (level.bytes + 1023) / 1024, Int((level.spanSeconds * 1000).rounded())]
        }

        // --- 1. The reader has read on to the sound's cap and stands: each picture it set aside is one count
        // (the ledger counts the copies), and the queue has only grown, so its level now is its peak.
        let top = pipeline.deferredVideoForTesting
        try #require(rig.audio.queued.count == rig.audio.capacity, "the sound did not fill its renderer: the reader's stop is not the sound's")
        try #require(top.count >= 4 && top.bytes > 1024 && top.spanSeconds > 0.1,
                     "too little was set aside to tell the numbers apart: \(top)")
        try #require(ledger.copies == top.count, "pictures have left the queue already: \(ledger.copies) copies, \(top.count) held")
        #expect(setAside(pipeline.liveCounters) == said(top.count, top))
        // --- 2. That read opened the next window where the queue stands: nothing set aside in it, the same peaks.
        #expect(setAside(pipeline.liveCounters) == said(0, top), "a queue that keeps holding shows its level")

        // --- 3. The sound is played out and the reader goes on: it passes the pictures' cap again and sets
        // more aside while the picture renderer is full, so the queue only grows. The packets are those
        // since the last read, and the peak is the new top.
        try #require(rig.video.queued.count == rig.video.capacity, "the picture renderer is not full: the loop would decode from the queue as it grows")
        rig.audio.playOut()
        settle(pipeline)
        let grown = pipeline.deferredVideoForTesting
        let added = ledger.copies - top.count
        try #require(added > 0, "the reader did not go on")
        try #require(grown.count == top.count + added, "pictures left the queue as it grew: \(top) then \(grown) with \(added) added")
        #expect(setAside(pipeline.liveCounters) == said(added, grown))

        // --- 4. The pictures are played out and the loop decodes from the queue: its level falls, and nothing
        // is set aside (the sound is full again). The window that saw the fall has the level it opened at as
        // its peak ...
        let copiesWhenStanding = ledger.copies
        rig.video.playOut()
        settle(pipeline)
        let lower = pipeline.deferredVideoForTesting
        try #require(lower.count > 0 && lower.count < grown.count && lower.bytes < grown.bytes && lower.spanSeconds < grown.spanSeconds,
                     "the queue did not fall, or fell to nothing: \(grown) then \(lower)")
        try #require(ledger.copies == copiesWhenStanding, "the reader set pictures aside while the sound was full")
        #expect(setAside(pipeline.liveCounters) == said(0, grown), "the peak is the most the queue held, not where it stands")
        // ... and the next one opens at the level after the fall.
        #expect(setAside(pipeline.liveCounters) == said(0, lower), "the window opened at the level the queue stood at")

        // --- 5. A release: the stop frees what is set aside. The window that saw it has the level it opened
        // at as its peak; after it the queue is empty, and so is the next window.
        pipeline.stop()
        try #require(pipeline.deferredVideoForTesting.count == 0, "the stop did not free the queue")
        #expect(setAside(pipeline.liveCounters) == said(0, lower), "the window that saw the release keeps the level it opened at")
        #expect(setAside(pipeline.liveCounters) == [0, 0, 0], "after the release the queue is empty")
    }

    @Test("The pictures come out in the order they were read, none lost and none twice - the same as without the queue")
    func testThePicturesStayInOrderNoneLostNoneDoubled() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let stream = try channel(lag: 2.0, pictures: 150)
        let frameBytes = try pictureBytes(of: stream, teardown)

        // The reference: the loop as it was, played out to the end.
        let reference = try playedOut(stream, deferral: .off, teardown)
        try #require(reference.pictures.count >= 140, "the reference run delivered \(reference.pictures.count) pictures")
        try #require(!reference.sound.isEmpty)
        try #require(isStrictlyIncreasing(reference.pictures))

        // The queue at its default bounds, and with the decoded pictures capped at three - the queue is
        // then in use for most of the stream.
        for (name, cap) in [("default caps", nil), ("a cap of three pictures", 3 * frameBytes)] as [(String, Int?)] {
            let ledger = PacketLedger()
            let queued = try playedOut(stream, deferral: ledger.settings(), ledger: ledger,
                                             maxPendingVideoBytes: cap, teardown)
            try #require(ledger.copies > 20, "\(name): the queue was hardly used (\(ledger.copies) copies)")
            #expect(queued.pictures == reference.pictures, "\(name): the pictures differ from the ones decoded at once")
            #expect(isStrictlyIncreasing(queued.pictures), "\(name): a picture is out of order or came twice")
            #expect(queued.sound == reference.sound, "\(name): the sound differs")
            #expect(ledger.copies == ledger.frees, "\(name): \(ledger.copies) copies, \(ledger.frees) freed")
        }
    }

    // MARK: - The bounds

    @Test("The queue stops the reader at its bound, seconds or bytes whichever comes first, and drops nothing")
    func testTheSetAsideQueueStopsTheReaderAtItsBoundsAndLosesNothing() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let stream = try channel(lag: 2.0, pictures: 150)
        let reference = try playedOut(stream, deferral: .off, teardown)
        try #require(reference.pictures.count >= 140)

        // --- Seconds: half a second of picture is 13 pictures at 24 a second; the sound is 49 away
        let bySeconds = PacketLedger()
        let seconds = try tuneIn(stream, live: tuning(), deferral: bySeconds.settings(maxSpanSeconds: 0.5),
                                       ledger: bySeconds, teardown)
        let spanned = seconds.pipeline.deferredVideoForTesting
        try #require(seconds.audio.enqueued.isEmpty, "the sound lies beyond the bound: the reader must stand at it")
        #expect(spanned.spanSeconds >= 0.49, "the reader stopped before the bound: \(spanned.spanSeconds) s")
        #expect(spanned.spanSeconds < 0.5 + 0.1, "the bound is asked before a read, so it is passed by one packet: \(spanned.spanSeconds) s")
        #expect(spanned.count >= 13 && spanned.count <= 15, "\(spanned.count) pictures set aside")

        // --- Bytes: a few kilobytes, the same stream
        let byBytes = PacketLedger()
        let bytes = try tuneIn(stream, live: tuning(), deferral: byBytes.settings(maxBytes: 3000),
                                     ledger: byBytes, teardown)
        let weighed = bytes.pipeline.deferredVideoForTesting
        try #require(bytes.audio.enqueued.isEmpty, "the sound lies beyond the bound: the reader must stand at it")
        let newest = try #require(byBytes.copySizes.last)
        try #require(byBytes.living == weighed.count)
        #expect(weighed.bytes >= 3000, "the reader stopped before the bound: \(weighed.bytes) bytes")
        #expect(weighed.bytes - newest < 3000, "the reader read on past the bound: \(weighed.bytes) bytes, the last \(newest)")

        // --- Neither dropped a picture: played out to the end, they are the pictures of the reference
        for (name, rig) in [("seconds", seconds), ("bytes", bytes)] {
            drain(rig, rounds: 90)
            #expect(presentationTimes(rig.video.enqueued) == reference.pictures, "\(name): the pictures differ")
            #expect(rig.ledger.copies == rig.ledger.frees, "\(name): a copy was never freed")
        }
    }

    // MARK: - The end of the stream

    @Test("At the end of the stream what is set aside is decoded first and the decoder's tail comes after it")
    func testTheEndOfTheStreamDecodesWhatIsSetAsideBeforeTheDecoderTail() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // 45 pictures with the sound 0.3 s behind them: 49 frames of sound, fewer than the renderer and the
        // loop's queue hold (32 and 24), so the reader wants sound to the very end of the stream; and the
        // decoded pictures capped at three, so most of the stream is set aside by the time it is read.
        let stream = try channel(lag: 0.3, pictures: 45)
        let frameBytes = try pictureBytes(of: stream, teardown)
        let cap = 3 * frameBytes

        let reference = try playedOut(stream, deferral: .off, maxPendingVideoBytes: cap, teardown)
        try #require(reference.pictures.count >= 40, "the reference run delivered \(reference.pictures.count) pictures")

        let ledger = PacketLedger()
        let rig = try tuneIn(stream, live: tuning(), ledger: ledger, maxPendingVideoBytes: cap, teardown)
        // The precondition: the whole stream has been read - pictures and sound - and most of the pictures
        // are still waiting compressed.
        let waiting = rig.pipeline.deferredVideoForTesting.count
        try #require(waiting >= 25, "only \(waiting) pictures were set aside when the reader was done")
        try #require(ledger.copies == ledger.frees + waiting)

        drain(rig, rounds: 60)
        #expect(presentationTimes(rig.video.enqueued) == reference.pictures, "the pictures differ from the ones decoded at once")
        #expect(rig.pipeline.deferredVideoForTesting.count == 0)
        #expect(ledger.copies == ledger.frees)
        #expect(rig.pipeline.state != .failed, "the stream failed")
    }

    @Test("At the end of the stream with the clock still held, the decoder's tail does not overtake the pictures set aside (a gate cap below the loop's cap)")
    func testTheDecoderTailDoesNotOvertakeWhatIsSetAsideWhileTheClockIsHeld() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // 60 pictures and one audio PES (224 ms), which never covers the margin of a second: nothing but the
        // gate's timer opens the gate, so the whole stream is read with the clock held.
        let stream = try TransportStreamFixture.load().withAudioBehindThePicture(by: 0.5, firstAudioPES: 1, pictures: 60)
        let reference = try playedOut(stream, deferral: .off, teardown)
        try #require(reference.pictures.count >= 55, "the reference run delivered \(reference.pictures.count) pictures")

        // The gate's cap is 6 pictures, below the loop's own cap (16): the decoded pictures are full for the
        // hold while the loop's cap still says there is room - the one case in which only the check at the end
        // of the stream keeps the decoder's tail (which ends the decoder's input) behind the pictures set aside.
        let ledger = PacketLedger()
        let rig = try tuneIn(stream, live: tuning(margin: 1000, holdFrames: 6), ledger: ledger,
                                   parked: true, teardown)
        rig.pipeline.play()
        rig.video.unpark()
        settle(rig.pipeline)

        // The precondition: the clock is held, the stream has been read to its end, most pictures wait compressed.
        let waiting = rig.pipeline.deferredVideoForTesting.count
        try #require(rig.timeline.starts == 0 && clockOpeners(rig).isEmpty, "the gate opened: nothing is held")
        try #require(rig.pipeline.state == .playing)
        try #require(waiting >= 35, "only \(waiting) pictures were set aside")
        try #require(ledger.copies == ledger.frees + waiting)
        #expect(rig.pipeline.state != .failed, "failed: \(String(describing: rig.pipeline.failureError))")

        // The timer opens the gate; the clock runs and the renderers play everything out.
        rig.time.fire(0)
        drain(rig, rounds: 90)
        #expect(clockOpeners(rig) == [.timer])
        #expect(rig.pipeline.state != .failed, "failed: \(String(describing: rig.pipeline.failureError))")
        #expect(presentationTimes(rig.video.enqueued) == reference.pictures, "the pictures differ from the ones decoded at once")
        #expect(rig.pipeline.deferredVideoForTesting.count == 0)
        #expect(ledger.copies == ledger.frees)
    }

    // MARK: - Release

    @Test("Stopping frees every picture that was set aside, once")
    func testStoppingFreesWhatIsSetAside() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let ledger = PacketLedger()
        let rig = try tuneIn(try channel(lag: 2.0), live: tuning(), ledger: ledger, teardown)
        let waiting = rig.pipeline.deferredVideoForTesting.count
        try #require(waiting > 0, "nothing was set aside: the stop has nothing to free")
        try #require(ledger.living == waiting)

        rig.pipeline.stop()

        #expect(ledger.living == 0, "\(ledger.living) copies were never freed")
        #expect(ledger.frees == ledger.copies)
        #expect(rig.pipeline.deferredVideoForTesting.count == 0)
        #expect(rig.pipeline.deferredVideoForTesting.bytes == 0)
    }

    /// A pipeline whose renderer can fail (a recovery is a seek of its feed queue that flushes
    /// and refills) and whose feed queue a test can hold still inside the flush.
    private struct RecoveryRig {
        let pipeline: SoftwarePlaybackPipeline
        let video: FailableVideoSink
        let pause: SeekPause
        let ledger: PacketLedger
    }

    /// A file, not a relay: the recovery seeks the demuxer back to the playhead, which a channel's
    /// relay (a plain 200 with no ranges) cannot do - its refused seek leaves the stream at its end.
    private func tuneInForRecovery(
        _ stream: TransportStreamFixture, ledger: PacketLedger, _ teardown: Teardown
    ) throws -> RecoveryRig {
        let live = tuning()
        var pacing = SoftwarePlaybackPipeline.Pacing()
        pacing.deferredVideo = ledger.settings()
        let pause = SeekPause()
        let video = FailableVideoSink(pause: pause)
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: RecordingAudioSink(), timeline: LockedTimeline(), pacing: pacing,
            allowHardwareDecode: false, live: live, timing: ManualTiming().timing
        )
        teardown.add { pipeline.stop() }
        // A feed queue left standing inside the flush (a test that failed on its way there) must not keep
        // `stop()` waiting: this runs first.
        teardown.add { pause.release() }
        let file = try stream.write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        try pipeline.load(url: file)
        settle(pipeline)
        return RecoveryRig(pipeline: pipeline, video: video, pause: pause, ledger: ledger)
    }

    @Test("A flush frees what was set aside before the renderers are flushed, and the loop sets aside afresh after it")
    func testAFlushFreesWhatIsSetAsideBeforeTheRenderersAreFlushed() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let ledger = PacketLedger()
        let rig = try tuneInForRecovery(try channel(lag: 2.0), ledger: ledger, teardown)
        let waiting = rig.pipeline.deferredVideoForTesting.count
        try #require(waiting > 0, "nothing was set aside: the flush has nothing to free")
        let copiesBefore = ledger.copies

        // The renderer fails; the pipeline's recovery flushes everything - the feed queue is held still
        // inside the renderer's flush, which the recovery makes after it has cleared its own queues.
        rig.pause.arm(.flush)
        try #require(rig.video.fail(), "the pipeline does not listen to its renderer")
        let held = rig.pause.waitUntilHeld()
        let livingAtTheFlush = ledger.living
        // Let go whether it stood there or not: a failure of the test must not park the queue.
        rig.pause.release()
        try #require(held, "the feed queue never reached the renderer's flush")
        settle(rig.pipeline)

        #expect(livingAtTheFlush == 0, "\(livingAtTheFlush) copies were still held when the renderers were flushed")
        #expect(ledger.frees >= waiting)
        // The loop went on from where the demuxer stood and set pictures aside again, for the new position.
        #expect(ledger.copies > copiesBefore, "nothing was set aside after the flush")
        #expect(ledger.living == rig.pipeline.deferredVideoForTesting.count, "a copy is neither held nor freed")
    }

    @Test("A track switch or an offset change that rewinds the demuxer frees what was set aside, as a flush does")
    func testARewindForANewAudioOffsetFreesWhatIsSetAside() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // A file, because a channel's relay cannot be rewound (and a pipeline that cannot rewind keeps
        // what it has set aside: they are the next pictures in line).
        let file = try channel(lag: 2.0).write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        let ledger = PacketLedger()
        let rig = makeRig(live: tuning(), ledger: ledger, teardown)
        try rig.pipeline.load(url: file)
        settle(rig.pipeline)
        let waiting = rig.pipeline.deferredVideoForTesting.count
        try #require(waiting > 0, "nothing was set aside: the rewind has nothing to free")
        try #require(ledger.frees == 0, "the renderers did not play, so nothing may have been decoded from the queue")

        // The listener moves the sound a quarter of a second: the reader goes back to the playhead and
        // refills the sound from there - and the pictures it had set aside belong to the position it left.
        let done = DispatchSemaphore(value: 0)
        let accepted = HandedValue<Bool?>(nil)
        rig.pipeline.setAudioDelaySeconds(0.25) { ok in
            accepted.set(ok)
            done.signal()
        }
        try #require(done.wait(timeout: .now() + 10) == .success, "the offset change never finished")
        settle(rig.pipeline)

        #expect(accepted.get() == true)
        #expect(rig.pipeline.audioDelaySeconds == 0.25)
        #expect(ledger.frees >= waiting, "the rewind freed \(ledger.frees) of the \(waiting) packets of the old position")
        #expect(ledger.living == rig.pipeline.deferredVideoForTesting.count, "a copy is neither held nor freed")
    }

    @Test("An error ends the session and frees what was set aside")
    func testAnErrorFreesWhatIsSetAside() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let ledger = PacketLedger()
        // The fifth copy finds no memory: the stream fails like a read that failed.
        ledger.failCopy(number: 5)
        let rig = try tuneIn(try channel(lag: 2.0), live: tuning(), ledger: ledger, teardown)

        try #require(ledger.copies == 4, "the copy that fails must be the fifth: \(ledger.copies) were made")
        #expect(rig.pipeline.state == .failed)
        #expect(rig.pipeline.failureError != nil)
        #expect(ledger.living == 0, "\(ledger.living) copies were never freed")
        #expect(ledger.frees == 4)
        #expect(rig.pipeline.deferredVideoForTesting.count == 0)
    }

    // MARK: - A film

    @Test("A film sets nothing aside: its loop stops at its caps as it always did")
    func testAFilmSetsNothingAside() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let stream = try channel(lag: 2.0)

        // --- Counter-proof: the same bytes, played live with the same settings, set pictures aside
        let liveLedger = PacketLedger()
        _ = try tuneIn(stream, live: tuning(), ledger: liveLedger, teardown)
        try #require(liveLedger.copies > 0, "the settings do nothing for a live channel either")

        // --- A film: the file, no live tuning
        let file = try stream.write()
        teardown.add { try? FileManager.default.removeItem(at: file) }
        let ledger = PacketLedger()
        let film = makeRig(live: nil, ledger: ledger, teardown)
        try film.pipeline.load(url: file)
        settle(film.pipeline)
        // The loop stood at the film's hard cap (four times its depth of 6) with the sound unread ...
        try #require(film.pipeline.pendingVideoFramesForTesting == 24, "the loop must have stopped at its caps")
        try #require(film.audio.enqueued.isEmpty, "the sound must be behind the caps")
        // ... and set nothing aside, took no lock and kept no state of the live machinery.
        #expect(ledger.copies == 0)
        #expect(film.pipeline.deferredVideoForTesting.count == 0)
        #expect(film.pipeline.deferredVideoForTesting.bytes == 0)
        #expect(!film.pipeline.liveMachineryForTesting.exists)
        #expect(film.pipeline.liveMachineryForTesting.lockAcquisitions == 0)
        // A film plays on as before: the pictures come, in order, and nothing is ever set aside.
        drain(film, rounds: 20)
        #expect(ledger.copies == 0)
        let pictures = presentationTimes(film.video.enqueued)
        #expect(pictures.count >= 100)
        #expect(isStrictlyIncreasing(pictures))
        #expect(film.pipeline.deferredVideoForTesting.count == 0)
    }

    // MARK: - Memory pressure

    @Test("The caps memory pressure shrinks are lifted only while the clock is held, and apply again after it")
    func testTheMemoryPressureCapsAreLiftedOnlyWhileTheClockIsHeld() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let stream = try channel(lag: 2.0)
        // The gate's own cap: 30 pictures, between the pressure's 8 and the calm 16 ... and past both.
        let live = tuning(holdFrames: 30)

        // --- Calm, no clock to hold: the loop stands at its hard cap of 16 pictures
        let calm = try tuneIn(stream, live: live, teardown)
        let calmHeld = calm.pipeline.pendingVideoFramesForTesting
        #expect(calmHeld >= 16 && calmHeld <= 18, "calm: \(calmHeld)")

        // --- Under pressure, no clock to hold: it stands at 8 (a depth of 2, times 4)
        let squeezed = try tuneIn(stream, live: live, pressure: true, teardown)
        let squeezedHeld = squeezed.pipeline.pendingVideoFramesForTesting
        #expect(squeezedHeld >= 8 && squeezedHeld <= 10, "under pressure: \(squeezedHeld)")
        #expect(squeezedHeld < calmHeld, "the pressure shrank nothing")

        // --- Under pressure with the clock held (play() before the loop has read anything): both caps are
        // lifted and the gate's cap of 30 is what stops the decoding - the rest waits compressed, and the
        // sound opens the gate.
        let holding = try tuneIn(stream, live: live, pressure: true, parked: true, teardown)
        holding.pipeline.play()
        holding.video.unpark()
        settle(holding.pipeline)
        let heldPictures = holding.pipeline.pendingVideoFramesForTesting
        #expect(heldPictures >= 30 && heldPictures <= 32, "held, under pressure: \(heldPictures)")
        #expect(clockOpeners(holding) == [.audio])
        #expect(holding.pipeline.deferredVideoForTesting.count > 0)

        // --- The clock runs now: the pressure's cap applies again. Played out, the loop does not refill the
        // queue past it.
        drain(holding, rounds: 10)
        let afterwards = holding.pipeline.pendingVideoFramesForTesting
        #expect(afterwards <= 10, "the hold's lift outlived the hold: \(afterwards) pictures")
    }

    // MARK: - The hold counts the pictures set aside

    /// The picture rate of a channel of 1080i50: with it, the sound that is 1.3 s behind is 65 pictures away.
    private func channel50(lag: Double) throws -> TransportStreamFixture {
        try TransportStreamFixture.load().withPictureRate(50).withAudioBehindThePicture(by: lag, pictures: 240)
    }

    /// A channel asked to play before its loop has read anything but the first picture, with the
    /// gate's cap at 43 of its pictures (what 128 MiB is for 1080), and what came of it.
    private func playWithTheGatesCap(
        lag: Double, deferral: DeferredVideoQueue.Settings, ledger: PacketLedger, holdBytes: Int,
        _ teardown: Teardown
    ) throws -> (openers: [GateOpener], held: Int, setAside: Int, starts: Int) {
        let rig = try tuneIn(try channel50(lag: lag), live: tuning(holdBytes: holdBytes), deferral: deferral,
                                   ledger: ledger, parked: true, teardown)
        rig.pipeline.play()
        rig.video.unpark()
        settle(rig.pipeline)
        return (clockOpeners(rig), rig.pipeline.pendingVideoFramesForTesting,
                rig.pipeline.deferredVideoForTesting.count, rig.timeline.starts)
    }

    @Test("A 1080-sized channel at 50 pictures a second whose sound is behind the gate's cap starts its clock by the sound, not by the cap")
    func testTheClockStartsByAudioWhenTheSoundIsBehindTheGatesCapOfPictures() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let frameBytes = try pictureBytes(of: try channel50(lag: 1.3), teardown)
        // 43 pictures (and a half: the cap is reached by the 44th, as in the cap test of `LiveGateTests`).
        let holdBytes = 43 * frameBytes + frameBytes / 2

        // --- Counter-proof: with the queue off the cap is reached with the sound still in the stream
        let off = try playWithTheGatesCap(lag: 1.3, deferral: .off, ledger: PacketLedger(),
                                                holdBytes: holdBytes, teardown)
        try #require(off.openers == [.holdCap], "the cap must open it without the queue: \(off.openers)")
        try #require(off.held >= 43, "the cap was not reached: \(off.held) pictures held")

        // --- With the queue: the pictures past the cap wait compressed, the reader reaches the sound
        for lag in [0.8, 1.3] {
            let ledger = PacketLedger()
            let on = try playWithTheGatesCap(lag: lag, deferral: ledger.settings(), ledger: ledger,
                                                   holdBytes: holdBytes, teardown)
            #expect(on.openers == [.audio], "lag \(lag) s: the clock started by \(on.openers)")
            #expect(on.starts == 1, "lag \(lag) s: the clock started \(on.starts) times")
            // The decoded pictures stayed at the gate's cap - the ones past it were not decoded.
            #expect(on.held <= 45, "lag \(lag) s: \(on.held) pictures were decoded into a cap of 43")
            if lag > 1.0 {
                #expect(on.setAside > 0, "lag \(lag) s: nothing was set aside")
                #expect(ledger.living == on.setAside)
            }
        }
    }

    @Test("When the set-aside queue is full the gate opens by its cap, as it did before the queue")
    func testWhenTheSetAsideQueueIsFullTheGateOpensByItsCap() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        let frameBytes = try pictureBytes(of: try channel50(lag: 1.3), teardown)
        let holdBytes = 43 * frameBytes + frameBytes / 2

        // --- Counter-proof: the same stream with room in the queue opens by the sound
        let roomy = PacketLedger()
        let withRoom = try playWithTheGatesCap(lag: 1.3, deferral: roomy.settings(), ledger: roomy,
                                                     holdBytes: holdBytes, teardown)
        try #require(withRoom.openers == [.audio], "with room the sound must open it: \(withRoom.openers)")

        // --- A queue of one byte takes the first picture the reader reads past the cap and is full
        let full = PacketLedger()
        let byBytes = try playWithTheGatesCap(lag: 1.3, deferral: full.settings(maxBytes: 1), ledger: full,
                                                    holdBytes: holdBytes, teardown)
        #expect(byBytes.openers == [.holdCap], "a full queue: the clock started by \(byBytes.openers)")
        #expect(byBytes.setAside >= 1 && byBytes.setAside <= 2, "\(byBytes.setAside) pictures set aside")
        #expect(byBytes.held >= 43 && byBytes.held <= 45)

        // --- The same with the queue full by seconds: a tenth of a second is five pictures at 50 a second
        let spanned = PacketLedger()
        let bySeconds = try playWithTheGatesCap(lag: 1.3, deferral: spanned.settings(maxSpanSeconds: 0.1),
                                                      ledger: spanned, holdBytes: holdBytes, teardown)
        #expect(bySeconds.openers == [.holdCap], "a full queue: the clock started by \(bySeconds.openers)")
        #expect(bySeconds.setAside >= 5 && bySeconds.setAside <= 8, "\(bySeconds.setAside) pictures set aside")
    }
}
