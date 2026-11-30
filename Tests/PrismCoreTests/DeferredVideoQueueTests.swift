import Testing
import Foundation
import Libavcodec
import Libavutil
@testable import PrismCore

/// The set-aside queue of a live pump on its own (`DeferredVideoQueue`): the order it
/// keeps, the bound it is asked, what it frees - with packets made by hand and the
/// real `av_packet_clone` / `av_packet_free`, counted through `PacketLedger`. What the
/// pump does with it is `PumpDeferralTests`.
@Suite("Picture packets set aside (the queue itself)")
struct DeferredVideoQueueTests {

    private let timeBase = AVRational(num: 1, den: 90_000)

    private func makeQueue(
        _ ledger: PacketLedger, maxBytes: Int = 6 << 20, maxSpanSeconds: Double = 4.0
    ) -> DeferredVideoQueue {
        DeferredVideoQueue(ledger.settings(maxBytes: maxBytes, maxSpanSeconds: maxSpanSeconds))
    }

    /// Put a packet in, as the pump does: the queue keeps a copy, the demuxer's own packet is let go.
    private func append(
        _ queue: inout DeferredVideoQueue, size: Int = 100, dts: Int64? = nil, pts: Int64? = nil, tag: UInt8 = 0
    ) throws {
        var packet: UnsafeMutablePointer<AVPacket>? = makeTestPacket(size: size, dts: dts, pts: pts, tag: tag)
        defer { av_packet_free(&packet) }
        try queue.append(packet!, timeBase: timeBase)
    }

    /// Take everything out, oldest first, freeing each as the pump does after it has decoded it.
    private func takeAll(from queue: inout DeferredVideoQueue) -> [UInt8] {
        var tags: [UInt8] = []
        while let packet = queue.popFirst() {
            tags.append(packet.pointee.data[0])
            queue.free(packet)
        }
        return tags
    }

    @Test("Packets leave the queue in the order they came in, and each is a copy that outlives the original")
    func testPacketsLeaveInTheOrderTheyCameIn() throws {
        let ledger = PacketLedger()
        var queue = makeQueue(ledger)
        for tag in 1...6 { try append(&queue, size: 10 * tag, dts: Int64(tag) * 3750, tag: UInt8(tag)) }
        try #require(queue.count == 6)
        // The originals were freed by `append`; what the queue holds must still carry its bytes.
        #expect(queue.bytes == 10 + 20 + 30 + 40 + 50 + 60)

        let popped = queue.popFirst()
        let first = try #require(popped)
        #expect(first.pointee.data[0] == 1, "the oldest packet leaves first")
        #expect(first.pointee.size == 10)
        queue.free(first)
        #expect(takeAll(from: &queue) == [2, 3, 4, 5, 6], "the rest leave in the order they came in")
        #expect(queue.popFirst() == nil)
        #expect(queue.isEmpty && queue.bytes == 0)
        #expect(ledger.copies == 6 && ledger.frees == 6)
    }

    @Test("The bound is bytes or seconds, whichever is reached first, and is asked before a read")
    func testTheBoundIsBytesOrSecondsWhicheverIsReachedFirst() throws {
        // --- Bytes first: 250 bytes, over four seconds of room
        var byBytes = makeQueue(PacketLedger(), maxBytes: 250, maxSpanSeconds: 4.0)
        #expect(byBytes.hasRoom, "an empty queue has room")
        try append(&byBytes, size: 100, dts: 0)
        try append(&byBytes, size: 100, dts: 3750)
        #expect(byBytes.hasRoom, "200 bytes are under 250")
        try append(&byBytes, size: 100, dts: 7500)
        #expect(!byBytes.hasRoom, "300 bytes are past 250")

        // --- Seconds first: a second, over a megabyte of room
        var bySeconds = makeQueue(PacketLedger(), maxBytes: 1 << 20, maxSpanSeconds: 1.0)
        try append(&bySeconds, size: 10, dts: 0)
        try append(&bySeconds, size: 10, dts: 80_000)
        #expect(bySeconds.hasRoom, "0.89 s are under a second")
        try append(&bySeconds, size: 10, dts: 100_000)
        #expect(bySeconds.spanSeconds > 1.0)
        #expect(!bySeconds.hasRoom, "1.11 s are past a second")

        // --- Neither reached
        var both = makeQueue(PacketLedger(), maxBytes: 1 << 20, maxSpanSeconds: 4.0)
        try append(&both, size: 10, dts: 0)
        try append(&both, size: 10, dts: 90_000)
        #expect(both.hasRoom)
    }

    @Test("A packet that was read is kept even when the queue had no room: the bound stops the reader, never a packet")
    func testAPacketIsKeptWhateverTheBoundSaid() throws {
        let ledger = PacketLedger()
        var queue = makeQueue(ledger, maxBytes: 10, maxSpanSeconds: 4.0)
        try append(&queue, size: 500, dts: 0, tag: 1)
        try #require(!queue.hasRoom, "the first packet already fills a queue of ten bytes")
        // A pump that read on regardless (the packet was in its hand) loses nothing.
        try append(&queue, size: 500, dts: 3750, tag: 2)
        try append(&queue, size: 500, dts: 7500, tag: 3)
        #expect(queue.count == 3)
        #expect(queue.bytes == 1500)
        #expect(takeAll(from: &queue) == [1, 2, 3])
    }

    @Test("Releasing frees every packet that is held, once, and leaves the queue empty and usable")
    func testReleaseAllFreesEveryPacketOnce() throws {
        let ledger = PacketLedger()
        var queue = makeQueue(ledger)
        for tag in 1...5 { try append(&queue, size: 40, dts: Int64(tag) * 3750, tag: UInt8(tag)) }
        let poppedOne = queue.popFirst()
        let taken = try #require(poppedOne)
        queue.free(taken)
        try #require(ledger.copies == 5 && ledger.frees == 1)

        #expect(queue.releaseAll() == 4, "four packets were left")
        #expect(ledger.frees == 5, "every copy is freed")
        #expect(ledger.living == 0)
        #expect(queue.isEmpty && queue.bytes == 0 && queue.count == 0)
        #expect(queue.releaseAll() == 0, "a second release frees nothing")
        #expect(ledger.frees == 5, "nothing is freed twice")

        // Usable afterwards: a new position starts a new queue.
        try append(&queue, size: 40, dts: 0, tag: 9)
        #expect(takeAll(from: &queue) == [9])
        #expect(ledger.copies == 6 && ledger.frees == 6)
    }

    @Test("A queue that is switched off has no room and takes nothing; the defaults are the brief's 6 MiB and 4 s")
    func testAQueueThatIsOffHasNoRoomAndTheDefaultsAreTheBriefs() {
        let defaults = DeferredVideoQueue.Settings()
        #expect(defaults.maxBytes == 6 << 20)
        #expect(defaults.maxSpanSeconds == 4.0)
        #expect(defaults.isOn)
        #expect(DeferredVideoQueue().isOn)
        #expect(DeferredVideoQueue().hasRoom)

        #expect(!DeferredVideoQueue.Settings.off.isOn)
        let off = DeferredVideoQueue(.off)
        #expect(!off.isOn)
        #expect(!off.hasRoom, "an off queue never lets the reader pass a full picture queue")

        var noBytes = DeferredVideoQueue.Settings()
        noBytes.maxBytes = 0
        #expect(!noBytes.isOn)
        var noSeconds = DeferredVideoQueue.Settings()
        noSeconds.maxSpanSeconds = 0
        #expect(!noSeconds.isOn)
        #expect(!DeferredVideoQueue(noBytes).hasRoom)
        #expect(!DeferredVideoQueue(noSeconds).hasRoom)
    }

    @Test("A copy that cannot be made throws, and the queue is as it was")
    func testACopyThatCannotBeMadeThrowsAndLeavesTheQueueAsItWas() throws {
        let ledger = PacketLedger()
        ledger.failCopy(number: 2)
        var queue = makeQueue(ledger)
        try append(&queue, size: 30, dts: 0, tag: 1)

        var thrown: (any Error)?
        do { try append(&queue, size: 70, dts: 3750, tag: 2) } catch { thrown = error }
        let failure = try #require(thrown as? FFmpegError, "the copy that found no memory must throw")
        #expect(failure.code == swift_AVERROR(ENOMEM))
        #expect(queue.count == 1)
        #expect(queue.bytes == 30, "the failed copy is not counted")

        // The third copy works: the queue was not harmed.
        try append(&queue, size: 50, dts: 7500, tag: 3)
        #expect(takeAll(from: &queue) == [1, 3])
        #expect(ledger.living == 0)
    }

    @Test("The span is the stream time between the oldest and the newest packet that has a time - decode time first")
    func testTheSpanComesFromTheTimesOfThePackets() throws {
        var queue = makeQueue(PacketLedger())
        #expect(queue.spanSeconds == 0, "an empty queue spans nothing")
        try append(&queue, dts: 90_000)
        #expect(queue.spanSeconds == 0, "one packet spans nothing")

        // Packets with no time at either end are not counted: the span is between the ones that have one.
        var sparse = makeQueue(PacketLedger())
        try append(&sparse)
        try append(&sparse, dts: 0)
        try append(&sparse)
        try append(&sparse, dts: 45_000)
        try append(&sparse)
        #expect(abs(sparse.spanSeconds - 0.5) < 1e-9, "span \(sparse.spanSeconds)")

        // A packet with a presentation time only is counted by it.
        var presented = makeQueue(PacketLedger())
        try append(&presented, pts: 0)
        try append(&presented, pts: 90_000)
        #expect(abs(presented.spanSeconds - 1.0) < 1e-9)

        // Both: the decode time wins (a B-frame's presentation time is later than its decode time).
        var both = makeQueue(PacketLedger())
        try append(&both, dts: 0, pts: 90_000)
        try append(&both, dts: 45_000, pts: 100_000)
        #expect(abs(both.spanSeconds - 0.5) < 1e-9, "the decode times are 0.5 s apart, the presentation times 0.11 s")

        // Never negative: a stream whose time stepped back is not a span below zero.
        var backwards = makeQueue(PacketLedger())
        try append(&backwards, dts: 90_000)
        try append(&backwards, dts: 0)
        #expect(backwards.spanSeconds == 0)
    }
    // MARK: - What the queue tells the counters

    /// The three numbers of the pictures set aside, in the order of `LiveCounters`.
    private func setAside(_ counted: LiveCounters) -> [Int] {
        [counted.deferredPackets, counted.deferredPeakKiB, counted.deferredPeakMilliseconds]
    }

    @Test("The counters hear of every packet put in, taken out and released - once each, a failed copy not at all - and read what the queue held")
    func testTheCountersHearWhatTheQueueHolds() throws {
        let ledger = PacketLedger()
        // A queue that tells a gauge what it holds after every change, as a live pipeline's does; the
        // gauge's clock stands still (nothing here is about time).
        let gauge = LiveCounterGauge(now: { 0 })
        var queue = DeferredVideoQueue(ledger.settings(), observer: gauge.queueObserver)
        try #require(gauge.acquisitions == 0)
        #expect(setAside(gauge.read()) == [0, 0, 0], "nothing set aside, nothing held")
        try #require(gauge.acquisitions == 1, "a read takes the lock once")

        // --- Three packets (700 bytes each, a half second apart) are put in: one count and one lock each,
        // and the peak is what the queue holds after the last: 2100 bytes (3 KiB rounded up), a second.
        for tag in 1...3 { try append(&queue, size: 700, dts: Int64(tag - 1) * 45_000, tag: UInt8(tag)) }
        #expect(gauge.acquisitions == 4, "one lock for each packet put in")
        #expect(setAside(gauge.read()) == [3, 3, 1000])

        // --- One is taken out to be decoded: nothing is set aside, the window's peak is where it opened ...
        let popped = queue.popFirst()
        let taken = try #require(popped)
        queue.free(taken)
        #expect(gauge.acquisitions == 6, "the read before, one lock for the packet taken out")
        #expect(setAside(gauge.read()) == [0, 3, 1000], "the peak is the most it held in the window, not where it stands")
        // ... and the window after it opens at the level the queue stands at: 1400 bytes, half a second.
        #expect(setAside(gauge.read()) == [0, 2, 500])

        // --- A packet that cannot be copied is not put in, and nothing is counted or locked for it
        ledger.failCopy(number: 4)
        let before = gauge.acquisitions
        #expect(throws: (any Error).self) { try append(&queue, size: 5000, dts: 90_000, tag: 4) }
        #expect(queue.count == 2)
        #expect(gauge.acquisitions == before, "a packet that did not get in is not counted")
        #expect(setAside(gauge.read()) == [0, 2, 500])

        // --- A release: the window that sees it keeps the level it opened at, and the next one opens empty
        try append(&queue, size: 1, dts: 90_000, tag: 5)
        #expect(queue.releaseAll() == 3)
        #expect(ledger.living == 0)
        #expect(setAside(gauge.read()) == [1, 2, 500])
        #expect(setAside(gauge.read()) == [0, 0, 0], "after the release the queue is empty")
        // Releasing nothing tells nobody anything.
        let idle = gauge.acquisitions
        #expect(queue.releaseAll() == 0)
        #expect(gauge.acquisitions == idle, "a release of an empty queue takes no lock")
        #expect(setAside(gauge.read()) == [0, 0, 0])
    }
}
