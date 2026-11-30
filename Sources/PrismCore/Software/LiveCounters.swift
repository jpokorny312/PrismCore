import Foundation

/// What a live pipeline counted about its sound and its reader since the last
/// time the host asked: the numbers that tell **whether the app or the source** is
/// the cause of an audio dropout, and whether the reader stood still for the
/// picture while the sound starved (`SoftwarePlaybackPipeline.liveCounters`).
///
/// Counting only: nothing in the pipeline's behaviour depends on a counter, and a
/// film has none (all zeros). The values are totals since the pipeline started, **except**
/// `audioAheadMinMilliseconds`, which is the smallest lead of the sound over the
/// clock since the host last read it and starts over with every read - a host that
/// logs every ten seconds reads a ten-second window.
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
        deferredLimitHitMilliseconds: Int = 0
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
    }

    /// Nothing counted: what a film reads, and what a live pipeline reads before it
    /// has counted anything.
    public static let zero = LiveCounters()
}

extension SoftwarePlaybackPipeline {

    /// The counters of a live pipeline (`LiveCounters`); zeros for a film.
    ///
    /// **The API skeleton returns zeros for everything**: the counting (written on the
    /// feed queue, published under a lock like `pendingVideoBytes`, read from any
    /// thread) is the behaviour that fills it in, in a later change. A host can build
    /// against the shape now.
    public var liveCounters: LiveCounters { .zero }
}
