import Foundation

/// The counting behind `LiveCounters`, as a plain value with no clock of its own
/// and no lock: the pipeline's feed loop tells it what happened (`audioEnqueued`,
/// `corruptPacket`, `readerHeld`), the time comes in as an argument, and
/// `read(at:)` says what has been counted. `LiveCounterGauge` is the part that
/// puts it under a lock and a clock for a live pipeline.
///
/// **Counting only.** Nothing the pipeline does depends on a number here.
///
/// What each number is, exactly (the ones a reader of a log might misread):
/// - **`audioAheadMinMilliseconds`**: before each audio buffer is handed to the
///   renderer, the end of the one handed over before it minus the clock - how much
///   sound the renderer still held at that moment, the lowest point of its queue.
///   Taken only while the clock runs and only from the second buffer of a run on.
///   Reading it starts the window over; `0` when nothing was measured in it.
/// - **`audioGaps` / `audioGapMilliseconds`**: the sound ran dry. A buffer handed to
///   the renderer *starts behind the clock* while the clock runs, **after the
///   sound has been in time at least once**. Consecutive such buffers are one gap;
///   the milliseconds are the part of those buffers that lay behind the clock,
///   which the renderer drops. The run of late buffers a start leaves behind the
///   clock, before the sound has been in time for the first time, is not a gap: it
///   is `LiveEvent.audioLate`'s, and nothing here repeats it.
/// - **`audioJumps`**: a buffer starts more than 100 ms away from the end of the
///   one before it (earlier or later): a discontinuity in the stream.
/// - **`corruptVideoPackets` / `corruptAudioPackets`**: packets the demuxer flagged
///   corrupt, per stream.
/// - **`discardedAudioPackets`**: packets the audio decoder could not decode **after the
///   join** and the pipeline threw away (`LiveEvent.audioPacketDiscarded`), a total; the
///   join's own drops are `SoftwarePlaybackPipeline.skippedPackets`' and not counted here.
/// - **`heldByVideoCap` / `deferredLimitHit`**: *episodes*, not passes. An episode
///   begins with the first feed-loop pass that stops because the decoded pictures
///   are at their cap while the sound wants more (`heldByVideoCap`); when the
///   compressed pictures set aside are switched on and full as well, it is
///   also one of `deferredLimitHit`. It ends with the first pass that does not
///   stop for that reason. The milliseconds add up the episodes, and an episode
///   that is still open counts up to the moment of the read.
/// - **`deferredPackets` / `deferredPeakKiB` / `deferredPeakMilliseconds`**: the
///   compressed pictures set aside (`DeferredVideoQueue`), all three **window values**.
///   The first counts the packets put at the queue's back since the last read. The
///   peaks are the most the queue held since then - its bytes in KiB, **rounded up**
///   (any content reads at least `1`, an empty queue `0`), and the stream time between
///   its oldest and newest packet in milliseconds. A read starts the window over with
///   the peaks at **the level the queue stands at that moment**, not at `0`: a queue
///   that keeps holding shows its level in every window, and a window in which nothing
///   was set aside and the queue is empty reads `0`, `0`, `0`.
struct LiveCounterBook {

    /// A buffer further than this from the end of the one before it is a jump.
    static let jumpSeconds = 0.1

    private var counted = LiveCounters()
    private var gapSeconds = 0.0
    private var aheadMinimum: Int?
    private var soundWasInTime = false
    private var inGap = false
    private var heldSince: UInt64?
    private var limitSince: UInt64?
    private var heldNanoseconds: UInt64 = 0
    private var limitNanoseconds: UInt64 = 0
    // The pictures set aside: how many in this window, where the queue stands (as it last
    // said) and the most it held in this window.
    private var setAsideInWindow = 0
    private var queueBytes = 0
    private var queueSpanSeconds = 0.0
    private var peakBytes = 0
    private var peakSpanSeconds = 0.0

    /// An audio buffer is being handed to the audio renderer.
    /// - Parameters:
    ///   - start: the buffer's presentation time, in seconds.
    ///   - end: its end, in seconds.
    ///   - previousEnd: the end of the buffer handed over before it; `nil` for the
    ///     first of a run (a start, a flush).
    ///   - clock: the clock's time in seconds **while it runs**; `nil` while it does
    ///     not (not started, paused, no valid time).
    mutating func audioEnqueued(start: Double, end: Double, previousEnd: Double?, clock: Double?) {
        if let previousEnd, abs(start - previousEnd) > Self.jumpSeconds {
            counted.audioJumps += 1
        }
        guard let clock else {
            inGap = false
            return
        }
        if let previousEnd {
            let lead = Int(((previousEnd - clock) * 1000).rounded())
            aheadMinimum = Swift.min(aheadMinimum ?? lead, lead)
        }
        if start < clock {
            // The start's own run of late buffers is `audioLate`'s: a gap is the sound
            // running dry after it has been in time.
            guard soundWasInTime else { return }
            if !inGap {
                counted.audioGaps += 1
                inGap = true
            }
            gapSeconds += Swift.max(0, Swift.min(end, clock) - start)
        } else {
            soundWasInTime = true
            inGap = false
        }
    }

    /// A packet of the selected video (`video`) or audio stream came with
    /// `AV_PKT_FLAG_CORRUPT`.
    mutating func corruptPacket(video: Bool) {
        if video {
            counted.corruptVideoPackets += 1
        } else {
            counted.corruptAudioPackets += 1
        }
    }

    /// The pipeline threw away an audio packet it could not decode, after the join
    /// (`LiveCounters.discardedAudioPackets`).
    mutating func audioPacketDiscarded() {
        counted.discardedAudioPackets += 1
    }

    /// What the feed loop's pass that has just ended did about the reader: whether it
    /// stopped for the video cap while the sound wanted more, and whether the
    /// set-aside pictures were full too. Called at every change of either answer (and
    /// harmless when called more often).
    mutating func readerHeld(byVideoCap: Bool, byDeferredLimit: Bool, at now: UInt64) {
        if byVideoCap {
            if heldSince == nil {
                counted.heldByVideoCap += 1
                heldSince = now
            }
        } else if let since = heldSince {
            heldNanoseconds += now >= since ? now - since : 0
            heldSince = nil
        }
        if byDeferredLimit {
            if limitSince == nil {
                counted.deferredLimitHit += 1
                limitSince = now
            }
        } else if let since = limitSince {
            limitNanoseconds += now >= since ? now - since : 0
            limitSince = nil
        }
    }

    /// The queue of picture packets set aside changed: a packet was put at its back
    /// (`packetAdded`), or packets left it (decoded, or freed by a release). `bytes` and
    /// `spanSeconds` are what it holds **after** the change - a release says `0`, `0`.
    mutating func setAsideQueueChanged(bytes: Int, spanSeconds: Double, packetAdded: Bool) {
        if packetAdded { setAsideInWindow += 1 }
        queueBytes = bytes
        queueSpanSeconds = spanSeconds
        peakBytes = Swift.max(peakBytes, bytes)
        peakSpanSeconds = Swift.max(peakSpanSeconds, spanSeconds)
    }

    /// What has been counted, as of `now`. Starts the windows of
    /// `audioAheadMinMilliseconds` and of the pictures set aside over.
    mutating func read(at now: UInt64) -> LiveCounters {
        var result = counted
        result.audioGapMilliseconds = Int((gapSeconds * 1000).rounded())
        result.audioAheadMinMilliseconds = aheadMinimum ?? 0
        let openHeld = heldSince.map { now >= $0 ? now - $0 : 0 } ?? 0
        let openLimit = limitSince.map { now >= $0 ? now - $0 : 0 } ?? 0
        result.heldByVideoCapMilliseconds = Int((heldNanoseconds + openHeld) / 1_000_000)
        result.deferredLimitHitMilliseconds = Int((limitNanoseconds + openLimit) / 1_000_000)
        result.deferredPackets = setAsideInWindow
        result.deferredPeakKiB = (Swift.max(0, peakBytes) + 1023) / 1024
        result.deferredPeakMilliseconds = Int((peakSpanSeconds * 1000).rounded())
        aheadMinimum = nil
        // The next window opens where the queue stands now.
        setAsideInWindow = 0
        peakBytes = queueBytes
        peakSpanSeconds = queueSpanSeconds
        return result
    }
}

/// `LiveCounterBook` for a live pipeline: written on the feed queue, **published
/// under a lock** of its own (like `HeldPictureGauge`) so that a host reads it from
/// any thread without waiting for the network, and with the clock it counts
/// milliseconds on injected (`SoftwarePlaybackPipeline.Timing.now`: nanoseconds of
/// a monotonic clock).
///
/// One per live pipeline; a film has none, and takes no lock for it.
final class LiveCounterGauge: @unchecked Sendable {

    private let lock = NSLock()
    private var book = LiveCounterBook()
    private var acquisitionCount = 0
    private let now: @Sendable () -> UInt64

    init(now: @escaping @Sendable () -> UInt64) {
        self.now = now
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        acquisitionCount += 1
        return body()
    }

    func audioEnqueued(start: Double, end: Double, previousEnd: Double?, clock: Double?) {
        locked { book.audioEnqueued(start: start, end: end, previousEnd: previousEnd, clock: clock) }
    }

    func corruptPacket(video: Bool) {
        locked { book.corruptPacket(video: video) }
    }

    func audioPacketDiscarded() {
        locked { book.audioPacketDiscarded() }
    }

    func readerHeld(byVideoCap: Bool, byDeferredLimit: Bool) {
        let moment = now()
        locked { book.readerHeld(byVideoCap: byVideoCap, byDeferredLimit: byDeferredLimit, at: moment) }
    }

    func setAsideQueueChanged(bytes: Int, spanSeconds: Double, packetAdded: Bool) {
        locked { book.setAsideQueueChanged(bytes: bytes, spanSeconds: spanSeconds, packetAdded: packetAdded) }
    }

    /// What a `DeferredVideoQueue` calls after every change, to be counted here: one lock
    /// per packet set aside, per packet decoded out of the queue and per release.
    var queueObserver: DeferredVideoQueue.Observer {
        { [self] bytes, spanSeconds, packetAdded in
            setAsideQueueChanged(bytes: bytes, spanSeconds: spanSeconds, packetAdded: packetAdded)
        }
    }

    /// The counters as they stand; starts the windows of `audioAheadMinMilliseconds` and
    /// of the pictures set aside over (`LiveCounters`).
    func read() -> LiveCounters {
        let moment = now()
        return locked { book.read(at: moment) }
    }

    /// For tests: how often a lock was taken.
    var acquisitions: Int { lock.withLock { acquisitionCount } }
}
