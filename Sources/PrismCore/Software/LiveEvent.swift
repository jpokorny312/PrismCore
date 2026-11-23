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
    /// There was nothing to wait for: the source has one track, so the clock
    /// starts at `play()`. (A source with both tracks that has no picture yet
    /// does not start by this: it holds, and the first picture starts the clock
    /// by `audio` or by `timer`.)
    case noGate
}

/// The moments of a live start, and the numbers the host logs next to them —
/// what the probe took with global counters, as values the pipeline hands over
/// (`SoftwarePlaybackPipeline.onLiveEvent`).
///
/// Each of the first five kinds comes once per pipeline, in the order they
/// happen: a start is one pipeline, so "once" is "once per start". Nothing is
/// reported for a film. The order is the start's usual one — startable packet,
/// picture decoded, picture enqueued, clock started — except for one start: a hold
/// that was waiting for the first picture (the sound had come first) starts the
/// clock the moment that picture anchors it, which is **before** the picture has
/// been handed to the display layer, so `clockStarted` comes before
/// `firstPictureEnqueued` there.
///
/// Two of the numbers have a case in which they are **never reported**, and the
/// absence is all the host has to go on there: see `skippedPackets` and
/// `audioLate`.
///
/// The last kind, `decoderFellBackToCPU`, is not part of that order: it comes
/// when a hardware decode fails, which can be at any time after the first
/// picture, and at most once per start.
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
    ///
    /// **Not reported either when no buffer is ever in time** — the sound stays
    /// behind the clock for good, or never comes — because the run of late
    /// buffers is closed by the first one that is in time, and nothing else
    /// closes it: no count is made up for a run that did not end. A host that has
    /// seen the clock start and hears nothing has this case, and the event that
    /// would say so is not coming.
    case audioLate(count: Int)
    /// What the join did not feed to a decoder: video packets before the first
    /// keyframe, and audio packets the audio decoder rejected as invalid before
    /// it produced its first buffer (`LiveTuning.skipUndecodableBeforeFirstKeyframe`).
    /// Reported once, when both joins are over: the video's at its first
    /// keyframe, the audio's at its first decoded audio buffer — the audio of a
    /// live multiplex often starts after the keyframe — **or when the audio
    /// decoder is given up on**: a stream whose audio goes on being rejected stops
    /// being a join after a bounded number of packets (64) and ends as an error,
    /// and the join is reported at that point, before the error, with the audio
    /// count it gave up at. Whichever is last, so both numbers are final. Not
    /// reported when the tuning does not skip.
    ///
    /// **Not reported when the audio join never ends**: a source whose audio
    /// track brings no packet (or none that gets as far as being rejected 64
    /// times) leaves the join open, and then neither the audio's end nor this
    /// event comes — a source whose sound never arrives, which the gate's time
    /// limit starts the clock for, is that. The absence of this event after the
    /// clock has started is how a host sees it; the numbers are not made up in
    /// the meantime, because they would not be final.
    case skippedPackets(video: Int, audio: Int)
    /// The video decoder gave up on VideoToolbox and went on in software: a
    /// hardware decode failed and the decoder reopened on the CPU, which a
    /// channel pays for in every picture that follows. `code` is the error the
    /// failing libavcodec call returned, as libavcodec spells it (a negative
    /// `AVERROR`), for the host's log; it says nothing the host can act on in
    /// words.
    ///
    /// At most once per start: the decoder does not try the hardware again for
    /// the stream it has given up on. **Not reported when there was no hardware
    /// decode to give up** — a source that never decoded on VideoToolbox (the
    /// codec has none, the machine has none, `allowHardwareDecode` was off, or
    /// deinterlacing took the CPU filter) goes on as it was and says nothing —
    /// and not when the reopen on the CPU itself fails: that is an error, not a
    /// fallback. It is reported after the CPU decoder is open, from the feed
    /// queue, and not tied to the order of the events above.
    case decoderFellBackToCPU(code: Int32)
}
