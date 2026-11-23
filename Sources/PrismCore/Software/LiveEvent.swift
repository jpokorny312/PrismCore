import Foundation

/// What opened a live pipeline's start gate — the moment its clock started
/// (`LiveTuning.Gate`).
public enum GateOpener: Sendable, Equatable {
    /// Decoded audio reached `marginMilliseconds` past the first picture: the
    /// clock starts with the sound ahead of it. The normal way, and the one a
    /// `play()` that finds the audio already there takes at once.
    case audio
    /// `maxWaitMilliseconds` ran out and the audio had not come.
    case timer
    /// The held pictures reached `holdFrames` or `holdBytes` before the audio
    /// came: the clock starts, the first audio buffers are late.
    case holdCap
    /// There was nothing to wait for: the source has one track (or no picture
    /// to put the audio next to), so the clock starts at `play()`.
    case noGate
}

/// The moments of a live start, and the numbers the host logs next to them —
/// what the probe took with global counters, as values the pipeline hands over
/// (`SoftwarePlaybackPipeline.onLiveEvent`).
///
/// Each of the first five kinds comes once per pipeline, in the order the start
/// goes: a start is one pipeline, so "once" is "once per start". Nothing is
/// reported for a film.
public enum LiveEvent: Sendable, Equatable {
    /// The first video packet the demuxer handed on that a decoder can start
    /// from: one libavformat flags as a keyframe (an IDR, or an I picture with
    /// the transport stream's random-access indicator or a recovery point).
    case firstStartablePacket
    /// The first picture out of the video decoder, before anything is done
    /// with it.
    case firstPictureDecoded
    /// The first picture handed to the display layer.
    case firstPictureEnqueued
    /// The clock started, and what let it (`GateOpener`). Not repeated when a
    /// paused pipeline plays on.
    case clockStarted(by: GateOpener)
    /// After the clock had started, `count` audio buffers reached the audio
    /// renderer already behind it (it drops them), before the first buffer that
    /// was in time. Reported once, when that run of late buffers ends; not at
    /// all when there was none, which is the case when the audio opened the
    /// gate. A later stall that makes audio late is not reported.
    case audioLate(count: Int)
    /// What the join did not feed to a decoder: video packets before the first
    /// keyframe, and audio packets the audio decoder rejected as invalid before
    /// it produced its first buffer (`LiveTuning.skipUndecodableBeforeFirstKeyframe`).
    /// Reported once, when both joins are over: at the first keyframe, or — the
    /// audio of a live multiplex often starts after it — at the first decoded
    /// audio buffer, whichever is later, so both numbers are final. Not
    /// reported when the tuning does not skip.
    case skippedPackets(video: Int, audio: Int)
}
