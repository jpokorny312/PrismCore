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
    /// film: this is never a standing "ignore bad data".
    ///
    /// Why: a channel is entered mid-GOP, and the first video packets
    /// reference pictures nobody has seen. In the probe they reached the
    /// decoder, VideoToolbox aborted on some starts and fell back to the CPU
    /// ("D9": 3 of 6 starts on a 720p50 channel in the spike, 1 of 11 at run
    /// 1202), and the software decoder rejected them as invalid data. That the
    /// packets *cause* the VideoToolbox aborts is a working assumption, not a
    /// proven fact — this switch is how a device run compares.
    public var skipUndecodableBeforeFirstKeyframe: Bool

    public init(
        analyzeDurationMicroseconds: Int = 500_000,
        probeSizeBytes: Int = 524_288,
        fpsProbeSize: Int = 3,
        lowDelayDecode: Bool = true,
        cpuSliceThreads: Int = 2,
        skipUndecodableBeforeFirstKeyframe: Bool = true
    ) {
        self.analyzeDurationMicroseconds = analyzeDurationMicroseconds
        self.probeSizeBytes = probeSizeBytes
        self.fpsProbeSize = fpsProbeSize
        self.lowDelayDecode = lowDelayDecode
        self.cpuSliceThreads = cpuSliceThreads
        self.skipUndecodableBeforeFirstKeyframe = skipUndecodableBeforeFirstKeyframe
    }

    /// The combination the probe measured (see the type's documentation).
    public static let measured = LiveTuning()
}
