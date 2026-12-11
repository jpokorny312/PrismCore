import Foundation

/// What a **live** source (a broadcast channel: one connection, no index, joined
/// wherever it happens to be) needs from the engine that a film does not.
///
/// A film is read for its structure and then played from the head — generous
/// analysis (`SourceOpenTuning`: 4 MB, 2 s), frame-threaded decode, a rewind to
/// zero after the probe. For a channel every second of analysis is a second of
/// black screen at the zap, and there is nothing to rewind to. A host that plays
/// one passes a `LiveTuning` to `SourceProbe.openDetached(…, live:)` (the open)
/// and to `SoftwarePlaybackPipeline(…, live:)` (the decode); a host that passes
/// none gets the film behaviour exactly as it was. `nil` is not "the default live
/// tuning", it is "not live".
///
/// The defaults are one **measured combination**, not a menu: the values of the
/// live probe (a throw-away branch of this repository, `claude/live-probe`, that
/// was never merged and may be gone), whose start times were taken on an Apple TV
/// 4K at device run 1202. `LiveTuning()` and `LiveTuning.measured` are the same
/// value. The fields are public because a host (or a test) may have a reason to
/// differ, not because the numbers are meant to move.
public struct LiveTuning: Sendable, Equatable {

    /// Microseconds of content `avformat_find_stream_info` may analyse
    /// (`analyzeduration`). A film's cap is 2 s (`SourceOpenTuning`); the probe
    /// measured a start with 0.5 s.
    public var analyzeDurationMicroseconds: Int

    /// Bytes libavformat may read while probing (`probesize`). A film's cap is
    /// 4 MB, sized for a Matroska header with dozens of tracks; the probe
    /// measured a start with 512 KiB.
    public var probeSizeBytes: Int

    /// Frames the frame-rate estimate may look at (`fpsprobesize`). FFmpeg's
    /// own default is 20 when the option is unset, which is what a film
    /// leaves it at; the probe measured a start with 3.
    public var fpsProbeSize: Int

    /// Decode without the reorder delay (`AV_CODEC_FLAG_LOW_DELAY`), so a
    /// frame comes out when it is decoded and not after the decoder has waited
    /// for a B-frame that may follow. Set on the video decoder's codec
    /// context on either route, as the probe measured it — for **H.264 and HEVC
    /// only**: libavcodec's MPEG-2 decoder reads the flag as "this stream has no
    /// B-frames" and would hand a stream that has them out in decoding order,
    /// and broadcast MPEG-2 has them. Every other codec keeps its normal output
    /// delay (`SoftwareVideoDecoder.wantsLowDelay`).
    public var lowDelayDecode: Bool

    /// Threads of the **CPU** video decoder, as *slice* threads: frame threads
    /// (the film default, as many as the machine has) hold one frame per
    /// thread before the first comes out, a delay a live start pays in full.
    /// `0` keeps the film default. The hardware route is not touched: with
    /// VideoToolbox the CPU does no pixel work and keeps its one thread.
    public var cpuSliceThreads: Int

    /// Join a stream where it is, not where a decoder can start. Until the
    /// video stream's first keyframe its packets do not go to the decoder at
    /// all; and an audio packet the decoder rejects as invalid (a PES the
    /// join cut) is dropped instead of ending the load — until the audio
    /// decoder has produced its first buffer, and at most for a bounded
    /// number of packets. **After** that an error is an error, as for a
    /// film: this is never a standing "ignore bad data". One exception, for the sound
    /// and only for a stream whose audio has started: a packet the audio decoder cannot
    /// decode is thrown away and the stream plays on (`LiveEvent.audioPacketDiscarded`,
    /// `LiveCounters.discardedAudioPackets`), at most 64 within ten seconds; the packet
    /// after that ends the stream with the decoder's own error, as ever. The picture has
    /// no such exception: a picture the decoder rejects after the first keyframe is an error.
    ///
    /// Why: a channel is entered mid-GOP, and the first video packets
    /// reference pictures nobody has seen. In the probe they reached the
    /// decoder, VideoToolbox aborted on some starts and fell back to the CPU
    /// ("D9": 3 of 6 starts on a 720p50 channel in the spike, 1 of 11 at run
    /// 1202), and the software decoder rejected them as invalid data. That the
    /// packets *cause* the VideoToolbox aborts is a working assumption, not a
    /// proven fact — this switch is how a device run compares.
    public var skipUndecodableBeforeFirstKeyframe: Bool

    /// How long a live join waits for the **parameter sets** (SPS and PPS; VPS too
    /// for HEVC) of a stream whose probe found none, in milliseconds from the first
    /// video packet. Such a stream (`extradata_size == 0`, the analysis ended before
    /// the first parameter sets came) cannot be joined at just any keyframe: a
    /// keyframe packet that does not carry them starts a decoder that has never
    /// seen them, and VideoToolbox cannot set itself up on it (the 15:50 ZDF start)
    /// or the CPU decoder rejects what follows. The join takes only a keyframe
    /// packet that carries them; when none has come by this limit - or by the start
    /// budget's deadline, whichever is earlier - the load fails with
    /// `SoftwarePlaybackPipeline.Failure.noParameterSets`, so that the host's own
    /// limit does not fire first and hide the cause. A stream whose probe found its
    /// parameter sets, and every film, never waits. Only used when
    /// `skipUndecodableBeforeFirstKeyframe` is on.
    ///
    /// `0` (or less) turns the rule **off**: the join takes any keyframe packet, as it did
    /// before the rule existed - the switch a device run compares with.
    public var parameterSetWaitMilliseconds: Int

    /// The host's whole budget for a start, in milliseconds **from the host's own
    /// start of the load** (`SoftwarePlaybackPipeline.load(probed:...loadStartedAt:)`;
    /// without it, from the pipeline's own `load`), or `0` for none, which is what
    /// a film and every host that does not set it get. The host has a limit of its
    /// own for "no picture yet" (the app's is 6 s, and it counts from before the
    /// probe, 2 to 2.5 s of it); two things inside the pipeline must end before it
    /// does, or its collective timeout hides the real cause:
    /// the wait for parameter sets, and the one retry of VideoToolbox after it failed
    /// on the first picture. Both stop at the **deadline**, `startBudget - 1000 ms`
    /// after the load began: the wait ends there at the latest, and a retry is made
    /// only if it can still end 1.5 s before it. The budget bounds nothing after the
    /// first picture.
    public var startBudgetMilliseconds: Int

    /// How long the feed loop sleeps, in milliseconds, whenever it comes round
    /// with nothing to read (both queues at their caps). AVFoundation calls the
    /// renderers' request block again at once while a renderer is still ready,
    /// so a pass that returns instantly is a busy loop — about one core in
    /// steady state, measured at 90 to 100 % in the probe; 5 ms took it away.
    /// `0` (or less) does not sleep. Only a live pipeline ever does: a film's
    /// feed loop returns as it always did.
    public var pumpBackoffMilliseconds: Int

    /// The start gate: when a live source's clock may start (`Gate`).
    public var gate: Gate

    /// Decoded pictures the feed loop keeps queued for the video renderer, in
    /// frames; a film's is 6 (`SoftwarePlaybackPipeline.Pacing`, about a
    /// quarter of a second at 24 fps). Live reads further ahead (14) because a
    /// channel carries its audio later than the picture of the same timestamp
    /// and the loop has to see the audio before it can stop reading for video
    /// (the hard cap on the queue is four times this, as for a film). Below 1
    /// is read as 1: a depth of 0 would be a feed loop that never reads.
    public var videoDepth: Int

    /// When the clock of a live source starts, and how much decoded picture the
    /// pipeline may hold while it waits (see `LiveTuning.gate`).
    ///
    /// A live multiplex carries a channel's audio 0.5 to 1 s later than the
    /// video of the same timestamp. A clock started at the first picture
    /// therefore finds every one of the first audio buffers already in its past
    /// and the renderer drops them: no sound for the first second. The gate
    /// holds the clock until **decoded** audio reaches `marginMilliseconds` past
    /// the first picture, and keeps the reader going meanwhile, because the
    /// audio is behind the picture in the stream and a reader that stops never
    /// sees it. It opens on whichever of three things comes first, and the
    /// pipeline says which (`LiveEvent.clockStarted(by:)`).
    ///
    /// **A clock starts on a picture.** It starts at the first picture's time and
    /// at no other, so a hold that has no picture yet (the sound came first, and
    /// the pipeline's `load` stopped at the sound's cap before the first keyframe)
    /// stays a hold, and the first picture starts the clock the moment it
    /// anchors it — by the sound if that covers it already, else by the limit if
    /// that has run out. A source with one track has nothing to wait for.
    ///
    /// **What a hold costs, in plain words.** While the clock is held the reader
    /// goes on past *all* its caps, the ones a film shrinks under memory pressure
    /// too; the hold's own cap below (`holdFrames`, `holdBytes`) **does not shrink
    /// under memory pressure either**. A host that wants to react to pressure
    /// during a hold does it itself: the memory guard of the app reads
    /// `SoftwarePlaybackPipeline.pendingVideoBytes` and `decodedFootprint` for
    /// that. Decoded audio collects meanwhile with **no count limit of its own**;
    /// what bounds it is the length of the hold — at most `maxWaitMilliseconds`
    /// of a live input once there is a picture (at 48 kHz, 1.5 s is about 0.6 MB
    /// of stereo decoded, about 1.7 MB of 5.1) — and, indirectly, `holdFrames` /
    /// `holdBytes`, which end the hold as soon as the pictures held reach them.
    public struct Gate: Sendable, Equatable {

        /// The audio must reach this far past the first picture, in
        /// milliseconds of decoded audio, before the clock starts. It is what
        /// keeps the first audio buffers ahead of the clock instead of behind it.
        public var marginMilliseconds: Int

        /// The longest the clock is held, in milliseconds from `play()`. A
        /// channel whose audio does not come (or comes later than this) is
        /// better with a picture and no sound than with neither. A clock cannot
        /// start before there is a picture to start it on: when the limit runs
        /// out with none, the hold goes on and the first picture starts the clock
        /// (`GateOpener.timer`), so a source that shows no picture at all has no
        /// deadline from this field — the host's own limit for that is what
        /// ends it.
        public var maxWaitMilliseconds: Int

        /// The most decoded pictures the pipeline holds while the clock is held
        /// (outside a hold the queue stops at four times `videoDepth`: 56 for
        /// live). When the held pictures reach this the clock starts at once:
        /// the first audio buffers are late and dropped, the sound sets in a
        /// moment later — better than the reader standing still, which stops
        /// it from ever seeing the audio. The same 96 whatever the memory
        /// pressure: it does not shrink (see above).
        public var holdFrames: Int

        /// The same limit in bytes of decoded pictures, which is what matters
        /// for a large picture: a frame is about 1.4 MB at 720p and about 3.1 MB
        /// at 1080p, so 96 of them are about 130 MB and 300 MB, and this limit
        /// is the one that binds there. Whichever of the two is reached first
        /// opens the gate. 128 MiB whatever the memory pressure: it does not
        /// shrink (see above).
        public var holdBytes: Int

        public init(
            marginMilliseconds: Int = 250,
            maxWaitMilliseconds: Int = 1500,
            holdFrames: Int = 96,
            holdBytes: Int = 128 << 20
        ) {
            self.marginMilliseconds = marginMilliseconds
            self.maxWaitMilliseconds = maxWaitMilliseconds
            self.holdFrames = holdFrames
            self.holdBytes = holdBytes
        }
    }

    public init(
        analyzeDurationMicroseconds: Int = 500_000,
        probeSizeBytes: Int = 524_288,
        fpsProbeSize: Int = 3,
        lowDelayDecode: Bool = true,
        cpuSliceThreads: Int = 2,
        pumpBackoffMilliseconds: Int = 5,
        gate: Gate = Gate(),
        videoDepth: Int = 14,
        skipUndecodableBeforeFirstKeyframe: Bool = true,
        parameterSetWaitMilliseconds: Int = 3000,
        startBudgetMilliseconds: Int = 0
    ) {
        self.analyzeDurationMicroseconds = analyzeDurationMicroseconds
        self.probeSizeBytes = probeSizeBytes
        self.fpsProbeSize = fpsProbeSize
        self.lowDelayDecode = lowDelayDecode
        self.cpuSliceThreads = cpuSliceThreads
        self.pumpBackoffMilliseconds = pumpBackoffMilliseconds
        self.gate = gate
        self.videoDepth = videoDepth
        self.skipUndecodableBeforeFirstKeyframe = skipUndecodableBeforeFirstKeyframe
        self.parameterSetWaitMilliseconds = parameterSetWaitMilliseconds
        self.startBudgetMilliseconds = startBudgetMilliseconds
    }

    /// The combination the probe measured (see the type's documentation).
    public static let measured = LiveTuning()
}
