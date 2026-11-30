import Testing
import Foundation
import CoreMedia
import CoreVideo
@testable import PrismCore

/// Where P1's rejoin (B1.2: a decoder reopened after a hardware failure asks for the
/// join again, `consumeRejoin`) meets P2's set-aside pictures (B3, `DeferredVideoQueue`):
/// a packet taken from the queue goes through the one decode place (`decodeVideoPacket`),
/// so a rejoin asked for on it ends the queue - what is left behind it is freed and
/// counted with the join's skipped packets, and none of it reaches the reopened decoder.
///
/// The hardware failure is the decoder's flag (`requestRejoinForTesting`), which is what
/// `recoverFromHardwareFailure` leaves behind: the CPU route is the one deterministic one.
@Suite("A rejoin asked for on a picture set aside", .serialized)
struct DeferredRejoinIntegrationTests {

    @Test("A rejoin on a packet from the set-aside queue frees and counts what is left, decodes none of it, and the join waits for the next live packet")
    func testARejoinOnASetAsidePacketEndsTheQueue() throws {
        let teardown = Teardown()
        defer { teardown.run() }
        // 45 pictures with the sound 0.3 s behind them and the decoded pictures capped at three:
        // the whole stream is read, and most of its pictures wait compressed (as in
        // PumpDeferralTests' end-of-stream case).
        let stream = try TransportStreamFixture.load().withAudioBehindThePicture(by: 0.3, pictures: 45)
        let file = try stream.write()
        teardown.add { try? FileManager.default.removeItem(at: file) }

        let ledger = PacketLedger()
        var pacing = SoftwarePlaybackPipeline.Pacing()
        pacing.deferredVideo = ledger.settings()
        let video = ParkingVideoSink(parksTheFeedQueue: false)
        let audio = RecordingAudioSink()
        let time = ManualTiming()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: LockedTimeline(), pacing: pacing,
            allowHardwareDecode: false, live: Self.tuning(), timing: time.timing
        )
        teardown.add { pipeline.stop() }
        teardown.add { video.unpark() }

        // One decoded picture's size, from the first picture a plain load gives.
        try pipeline.load(url: file)
        settle(pipeline)
        let first = try #require(video.enqueued.first, "no picture came out of the load")
        let image = try #require(CMSampleBufferGetImageBuffer(first))
        var frameBytes = 0
        for plane in 0..<CVPixelBufferGetPlaneCount(image) {
            frameBytes += CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane)
        }
        try #require(frameBytes > 0)
        pipeline.stop()

        // The rig of the test: the same stream, the decoded pictures capped at three.
        let ledger2 = PacketLedger()
        var capped = SoftwarePlaybackPipeline.Pacing()
        capped.deferredVideo = ledger2.settings()
        capped.maxPendingVideoBytes = 3 * frameBytes
        let video2 = ParkingVideoSink(parksTheFeedQueue: false)
        let audio2 = RecordingAudioSink()
        let rig = SoftwarePlaybackPipeline(
            videoSink: video2, audioSink: audio2, timeline: LockedTimeline(), pacing: capped,
            allowHardwareDecode: false, live: Self.tuning(), timing: ManualTiming().timing
        )
        teardown.add { rig.stop() }
        teardown.add { video2.unpark() }
        try rig.load(url: file)
        settle(rig)

        // The precondition: the reader is done and pictures wait compressed; the join is over.
        let waiting = rig.deferredVideoForTesting.count
        try #require(waiting >= 25, "only \(waiting) pictures were set aside when the reader was done")
        try #require(!rig.joiningVideoForTesting, "the join of the start is not over")
        let skippedBefore = rig.skippedPackets.video
        let picturesBefore = video2.enqueued.count

        // The decoder will say, after the next packet it is handed, that it was reopened.
        try #require(rig.requestVideoRejoinForTesting())
        // The renderers play out: the pump's first work is the queue set aside.
        for _ in 0..<4 {
            settle(rig)
            video2.playOut()
            audio2.playOut()
        }
        settle(rig)

        // One packet was taken out and decoded (the one the rejoin was asked on); every other one
        // was freed and counted with the join's skipped packets.
        #expect(rig.skippedPackets.video - skippedBefore == waiting - 1,
                "skipped \(rig.skippedPackets.video - skippedBefore) of the \(waiting - 1) left behind the rejoin")
        #expect(rig.deferredVideoForTesting.count == 0)
        #expect(ledger2.copies == ledger2.frees, "a set-aside packet was neither decoded nor freed")
        // None of them reached the reopened decoder: far fewer pictures came out than were waiting.
        #expect(video2.enqueued.count - picturesBefore < waiting / 2,
                "\(video2.enqueued.count - picturesBefore) pictures came out after the rejoin")
        // The join is looking for its start again: the next live packet goes through it.
        #expect(rig.joiningVideoForTesting)
        #expect(rig.state != .failed)
    }

    // MARK: - Helpers

    private static func tuning() -> LiveTuning {
        LiveTuning(
            analyzeDurationMicroseconds: 8_000_000,
            pumpBackoffMilliseconds: 5,
            gate: LiveTuning.Gate(
                marginMilliseconds: 250, maxWaitMilliseconds: 1500,
                holdFrames: 10_000, holdBytes: 1 << 40
            ),
            videoDepth: 4,
            skipUndecodableBeforeFirstKeyframe: true
        )
    }

    private func settle(_ pipeline: SoftwarePlaybackPipeline) {
        pipeline.waitForFeedQueue()
        pipeline.waitForFeedQueue()
    }
}
