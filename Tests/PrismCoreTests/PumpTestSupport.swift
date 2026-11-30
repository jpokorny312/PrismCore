import Foundation
import AVFoundation
import CoreMedia
import Libavcodec
import Libavutil
@testable import PrismCore

// Doubles for the tests of the live pump's set-aside pictures (`PumpDeferralTests`,
// `DeferredVideoQueueTests`) and of its counters (`LiveCounterTests`). The doubles the
// older live tests share (`LockedTimeline`, `ManualTiming`, `EventLog`, `Teardown`,
// `SeekPause`, `FailableVideoSink`) are in `LiveGateTests.swift`.

/// Every copy of a set-aside packet and every free of one, counted against each other
/// - the counter the brief asks for ("stop frees: count clones and frees"). It is
/// installed through `Pacing.deferredVideo` (`settings(...)`), so the queue under test
/// is the real one with only its allocator swapped for a counting one that calls the
/// real `av_packet_clone` and `av_packet_free`.
///
/// `living` is the copies not freed yet: at any moment the feed queue has nothing to
/// do, it must be the number of packets the queue holds (`deferredVideoForTesting`).
final class PacketLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var sizes: [Int] = []
    private var freed = 0
    private var attempts = 0
    private var failingAttempt: Int?

    /// Make the `attempt`-th copy (counting from 1) fail, as one that finds no memory does.
    func failCopy(number attempt: Int) { lock.withLock { failingAttempt = attempt } }

    /// Copies made.
    var copies: Int { lock.withLock { sizes.count } }
    /// Copies given back.
    var frees: Int { lock.withLock { freed } }
    /// Copies not given back yet.
    var living: Int { lock.withLock { sizes.count - freed } }
    /// The size in bytes of every copy that was made, in the order they were made.
    var copySizes: [Int] { lock.withLock { sizes } }

    /// The queue's settings, counting through this ledger.
    func settings(maxBytes: Int = 6 << 20, maxSpanSeconds: Double = 4.0) -> DeferredVideoQueue.Settings {
        var settings = DeferredVideoQueue.Settings()
        settings.maxBytes = maxBytes
        settings.maxSpanSeconds = maxSpanSeconds
        settings.clone = { [self] packet in
            let refused = lock.withLock { () -> Bool in
                attempts += 1
                return attempts == failingAttempt
            }
            if refused { return nil }
            guard let copy = av_packet_clone(packet) else { return nil }
            lock.withLock { sizes.append(Int(packet.pointee.size)) }
            return copy
        }
        settings.free = { [self] packet in
            lock.withLock { freed += 1 }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&owned)
        }
        return settings
    }
}

/// A video renderer (a `RecordingVideoSink` with the same queue of 8) that can **park
/// the feed queue the moment a load is over**: the pipeline asks it for samples at the
/// end of `load`, and a parking one queues a wait on the feed queue right there - ahead
/// of the pump that `load` queues behind it. The host's thread then has the pipeline to
/// itself (`play()` of a live source acts on the caller's thread), and what it does
/// reaches a pump that has not read a thing yet. `unpark()` lets the queue go.
///
/// Nothing that waits for the feed queue (`stop()`, the `...ForTesting` readers) may be
/// called while it is parked: they would wait for the pump that waits for them.
final class ParkingVideoSink: RecordingSink, VideoSampleSink {
    private let lock = NSLock()
    private var parksOnce: Bool
    private let parked = DispatchSemaphore(value: 0)

    init(parksTheFeedQueue parks: Bool = false) {
        parksOnce = parks
        super.init(capacity: 8)
    }

    override func requestSamples(on queue: DispatchQueue, using block: @escaping () -> Void) {
        super.requestSamples(on: queue, using: block)
        let park = lock.withLock { () -> Bool in
            defer { parksOnce = false }
            return parksOnce
        }
        guard park else { return }
        queue.async { [parked] in parked.wait() }
    }

    /// Let the feed queue go. Harmless when it was not parked.
    func unpark() { parked.signal() }

    func flush(removingDisplayedImage: Bool) {
        discardQueue()
    }
}

/// The monotonic clock of a pipeline's counters (`Timing.now`), moved by hand.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 5_000_000_000

    var now: UInt64 { lock.withLock { nanoseconds } }

    func advance(milliseconds: Int) {
        lock.withLock { nanoseconds += UInt64(milliseconds) * 1_000_000 }
    }
}

/// A set-aside-able packet made by hand: `size` bytes of `tag`, with the times given
/// (`nil` is "no timestamp"), in a 1/90000 time base like a transport stream's.
func makeTestPacket(
    size: Int = 100, dts: Int64? = nil, pts: Int64? = nil, tag: UInt8 = 0
) -> UnsafeMutablePointer<AVPacket> {
    let packet = av_packet_alloc()!
    av_new_packet(packet, Int32(size))
    memset(packet.pointee.data, Int32(tag), size)
    packet.pointee.dts = dts ?? swift_AV_NOPTS_VALUE()
    packet.pointee.pts = pts ?? swift_AV_NOPTS_VALUE()
    return packet
}

/// A value one thread writes and another reads.
final class HandedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ new: Value) { lock.withLock { value = new } }
    func get() -> Value { lock.withLock { value } }
}
