import Foundation

/// What a live pipeline counted about its sound and its reader since the last
/// time the host asked: the numbers that tell **whether the app or the source** is
/// the cause of an audio dropout, and whether the reader stood still for the
/// picture while the sound starved (`SoftwarePlaybackPipeline.liveCounters`).
///
/// Counting only: nothing in the pipeline's behaviour depends on a counter, and a
/// film has none (all zeros). The values are totals since the pipeline started, **except**
/// four **window values**, which cover the time since the host last read them and start
/// over with every read - a host that logs every ten seconds reads a ten-second window:
/// `audioAheadMinMilliseconds` (the smallest lead of the sound over the clock) and the
/// three of the set-aside pictures, `deferredPackets` (how many were set aside) and the
/// two peaks `deferredPeakKiB` and `deferredPeakMilliseconds` (the most the queue held).
/// A peak starts its window at the queue's level of that moment and not at 0, so a queue
/// that keeps holding shows its level in every window.
///
/// Two of the pairs are counted separately on purpose and mean different things:
/// `heldByVideoCap` is the reader stopping because the decoded pictures reached
/// their cap **while the sound wanted more**; `deferredLimitHit` is the reader
/// stopping because the compressed pictures it set aside (so that the sound could
/// still be read) reached **their** bound. With the setting-aside in place the first
/// is only the case where it is full or off.
public struct LiveCounters: Sendable, Equatable {

    /// The smallest lead, in milliseconds, of the audio handed to the renderer over
    /// the clock (`last enqueued audio end - clock`) since the last read. Negative when
    /// the clock was already past the end of the sound. `0` when nothing has been
    /// measured yet (no clock running, no audio enqueued).
    public var audioAheadMinMilliseconds: Int

    /// How often the audio renderer ran dry: a buffer was enqueued that starts behind
    /// the clock, with the clock running.
    public var audioGaps: Int
    /// How long those gaps were, in milliseconds, added up.
    public var audioGapMilliseconds: Int

    /// Packets libavformat flagged `AV_PKT_FLAG_CORRUPT` (what its MPEG-TS demuxer sets
    /// on a transmission error), per stream. Corrupt packets at the time of a
    /// dropout point at the source, none point at the app.
    public var corruptVideoPackets: Int
    public var corruptAudioPackets: Int

    /// Jumps of the audio's timestamps of more than 100 ms against the end of the
    /// buffer before (a discontinuity in the stream, not in the decoder).
    public var audioJumps: Int

    /// How often the reader stopped because the decoded pictures were at their cap
    /// while the sound wanted more, and for how long (milliseconds, added up).
    public var heldByVideoCap: Int
    public var heldByVideoCapMilliseconds: Int

    /// How often the reader stopped because the set-aside compressed pictures were at
    /// their bound, and for how long (milliseconds, added up).
    public var deferredLimitHit: Int
    public var deferredLimitHitMilliseconds: Int

    /// How many compressed picture packets were **set aside** since the last read: appended
    /// to the queue in which pictures wait compressed while the decoded ones are at their
    /// cap, so that the reader can go on to the sound (`DeferredVideoQueue`). `0` for a
    /// window in which the reader never needed it. A **window value**: a read starts it over.
    public var deferredPackets: Int

    /// The largest content of that queue since the last read, in KiB, **rounded up**: any
    /// content reads at least `1`. The window starts at the queue's level at the moment of
    /// the read, not at `0`; a window in which nothing was set aside and the queue is
    /// empty reads `0`. A **window value**.
    public var deferredPeakKiB: Int

    /// The largest stretch of stream time that queue held since the last read, in
    /// milliseconds: the span its bound of 4 seconds is asked about (the decode times of
    /// the oldest and the newest packet in it). Starts its window at the queue's level at
    /// the read like `deferredPeakKiB`. A **window value**.
    public var deferredPeakMilliseconds: Int

    /// Audio packets the decoder could not decode **after the join** and the pipeline threw
    /// away instead of ending the stream (a block damaged on the way: `[ac3] exponent
    /// out-of-range`). A total since the start. Not the packets the join drops while the
    /// decoder is still finding its feet (`SoftwarePlaybackPipeline.skippedPackets`): those
    /// are not counted here. At most 64 within ten seconds; the packet after them ends the
    /// stream with the decoder's own error, and this counter stays at 64.
    public var discardedAudioPackets: Int

    public init(
        audioAheadMinMilliseconds: Int = 0,
        audioGaps: Int = 0,
        audioGapMilliseconds: Int = 0,
        corruptVideoPackets: Int = 0,
        corruptAudioPackets: Int = 0,
        audioJumps: Int = 0,
        heldByVideoCap: Int = 0,
        heldByVideoCapMilliseconds: Int = 0,
        deferredLimitHit: Int = 0,
        deferredLimitHitMilliseconds: Int = 0,
        deferredPackets: Int = 0,
        deferredPeakKiB: Int = 0,
        deferredPeakMilliseconds: Int = 0,
        discardedAudioPackets: Int = 0
    ) {
        self.audioAheadMinMilliseconds = audioAheadMinMilliseconds
        self.audioGaps = audioGaps
        self.audioGapMilliseconds = audioGapMilliseconds
        self.corruptVideoPackets = corruptVideoPackets
        self.corruptAudioPackets = corruptAudioPackets
        self.audioJumps = audioJumps
        self.heldByVideoCap = heldByVideoCap
        self.heldByVideoCapMilliseconds = heldByVideoCapMilliseconds
        self.deferredLimitHit = deferredLimitHit
        self.deferredLimitHitMilliseconds = deferredLimitHitMilliseconds
        self.deferredPackets = deferredPackets
        self.deferredPeakKiB = deferredPeakKiB
        self.deferredPeakMilliseconds = deferredPeakMilliseconds
        self.discardedAudioPackets = discardedAudioPackets
    }

    /// Nothing counted: what a film reads, and what a live pipeline reads before it
    /// has counted anything.
    public static let zero = LiveCounters()
}
