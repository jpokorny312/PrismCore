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
/// `decoderFellBackToCPU` is not part of that order: it comes when a hardware
/// decode fails, which can be at any time after the first picture, and at most
/// once per start.
///
/// **What a start tells about itself, beyond its moments** (all live only, like
/// every event): `firstAccessUnit` (what the first packet the decoder was given
/// held), `firstPictureFields` (what the first decoded picture says about its
/// fields), `hardwareRefused` (VideoToolbox was asked for and the pictures came
/// in software), `hardwareRetried` (VideoToolbox failed on the first picture and
/// was opened once more), `skippedWaitingForParameterSets` (keyframes the join
/// passed over because the stream carried no parameter sets in them),
/// `routedByParameterSets` (what the SPS said about interlaced coding, and the
/// decoder's route because of it) and `libavMessage` (what libavcodec and
/// libavformat say about the stream, for the host's log). They are measurements
/// for the log: nothing in the pipeline waits for the host to read them, and a
/// host that ignores them loses a diagnosis and nothing else.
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

    /// The join passed over `count` keyframe packets because they did not carry the
    /// parameter sets the decoder needs (SPS and PPS; VPS too for HEVC), in a stream
    /// whose probe found none either (no extradata: the analysis ended before the
    /// first parameter sets came, which is what a channel joined mid-GOP does).
    /// A decoder started on such a packet is started blind: VideoToolbox cannot set
    /// itself up, and the CPU decoder rejects what follows. These packets are part
    /// of `skippedPackets.video` too; this says how many of those were keyframes.
    ///
    /// Reported once, **when the video join ends** - at the first packet that does
    /// carry them, or when the wait for them ran out and the load failed with
    /// `SoftwarePlaybackPipeline.Failure.noParameterSets` (the event comes first).
    /// **Not reported when there was nothing to wait for**: a stream whose probe
    /// found its parameter sets, a codec that has none in the bitstream, and every
    /// source whose first keyframe packet carried them - which is most.
    case skippedWaitingForParameterSets(count: Int)

    /// VideoToolbox failed on the first picture of the stream - before any picture
    /// had come out - and the decoder opened it **once more** instead of giving it
    /// up (`code` is libavcodec's error of the call that failed, as for
    /// `decoderFellBackToCPU`). The decoder starts again at the next keyframe that
    /// carries what a decoder needs (the join is armed again). Once per start at
    /// most, and only inside the start budget (`LiveTuning.startBudgetMilliseconds`):
    /// a failure that comes too late to be retried is `decoderFellBackToCPU` at once.
    /// A second failure is `decoderFellBackToCPU` as before.
    case hardwareRetried(code: Int32)

    /// The video decoder was **opened with VideoToolbox** and its first picture came
    /// in **software** (`pixelFormat` is libavutil's name for it, `"yuv420p"`):
    /// libavcodec refused the hardware without an error (its `get_format` falls back
    /// to the software format when the hardware cannot be set up), so no fall back
    /// was reported and the route silently became the CPU's - one thread, no
    /// deinterlacing. Once per start, from the feed queue, **right before**
    /// `firstPictureDecoded` (the decoder looks at the picture's format when it comes
    /// out, before it is emitted). Not reported for a decoder that was never on the
    /// hardware (the CPU was asked for, the machine has no device, a fall back reopened
    /// it on the CPU, or the parameter sets took the hardware away: `routedByParameterSets`),
    /// nor for one whose first picture came from the hardware.
    case hardwareRefused(pixelFormat: String)

    /// A message libavcodec or libavformat logged about the stream (`level` is its
    /// `AV_LOG_*` level, `text` one line with no address, host, path or token in it;
    /// the tap that makes them drops every line that has one). At most a dozen per
    /// start, identical consecutive lines collapsed. On the feed queue like every
    /// other event, **never** from inside libav's callback (which only puts the line
    /// in a ring, on whichever thread libav logged on): the host's closure runs like
    /// it does for every other event.
    case libavMessage(level: Int32, text: String)

    /// What the first picture the decoder produced says about its fields and its size,
    /// read off the decoded frame before anything is done with it: `interlaced` is
    /// libavcodec's `AV_FRAME_FLAG_INTERLACED`, `topFieldFirst` its
    /// `AV_FRAME_FLAG_TOP_FIELD_FIRST`, `width` and `height` the frame's own - **after
    /// cropping** (`AVFrame.width` and `.height`: a 1080-line picture coded as 1088 lines
    /// is 1080). The size is what really plays: a stream the probe could not measure
    /// reports 0x0 until a picture comes, and the host's rule on the size can only run
    /// on this. The fields decide whether a channel the probe calls "field unknown"
    /// really is interlaced. **A measurement only**: nothing is decided on it here.
    /// Once per start, right after `firstPictureDecoded`.
    case firstPictureFields(interlaced: Bool, topFieldFirst: Bool, width: Int, height: Int)

    /// What the first video packet the decoder was given held: `key` is
    /// libavformat's keyframe flag on it; `idr`, `sps` and `pps` are what its bytes
    /// say (an Annex B scan; HEVC's IDR types, SPS and PPS), all `false` for a
    /// packet that is not Annex B (the length-prefixed H.264 of a Matroska); and
    /// `byteCount` is its size. The packet the join starts on, once per start,
    /// before it is decoded: it comes with `firstStartablePacket` when that packet
    /// is the keyframe (after it), and alone for a join that does not wait for one
    /// (`LiveTuning.skipUndecodableBeforeFirstKeyframe` off).
    case firstAccessUnit(key: Bool, idr: Bool, sps: Bool, pps: Bool, byteCount: Int)

    /// What the stream's **sequence parameter set** said about how its pictures are
    /// coded, and what the video decoder was opened as because of it: `interlacedCoding`
    /// is the SPS's `frame_mbs_only_flag == 0` (field pictures or macroblock-adaptive
    /// frame/field coding: the coding tools of an interlaced broadcast, whatever the
    /// container says about the fields), `hardwareOff` that **the SPS took VideoToolbox
    /// away**: Apple's hardware decoder refuses such a stream (`VTDecompressionSession`
    /// answers `kVTVideoDecoderMalfunctionErr`, and libavcodec's hardware set-up then
    /// falls back to software without an error), so the decoder was opened for the CPU
    /// at once - with the live slice threads, and with the deinterlacer on. `false`
    /// for a stream the SPS calls progressive, and for a decoder that was never on
    /// the hardware.
    ///
    /// `width` and `height` are the picture size **the same SPS states**, after its cropping
    /// rectangle (`frame_cropping_flag`; the offsets are in units of two lines or four for
    /// field coding, as the standard has it) - what the first picture will measure, known
    /// before it exists, so that a host's rule on the size does not have to wait for it
    /// (compare `firstPictureFields`, which carries the size of the picture itself). `nil`
    /// when the SPS names a size that makes no picture (a cropping that leaves nothing).
    ///
    /// H.264 only, live only. Said once per start, **after `firstAccessUnit` and before
    /// the first picture** (the SPS is the decoder's extradata, or - when the probe found
    /// none - the one in the packet the join starts on, read before that packet is
    /// decoded). **Not said** when no SPS could be read or understood: the route is then
    /// what it always was.
    case routedByParameterSets(interlacedCoding: Bool, hardwareOff: Bool, width: Int?, height: Int?)

    /// After the join, the audio decoder could not decode a packet - damaged on its way (for
    /// AC-3, the code -16976906 of a device log) - and the pipeline **threw it away** and played on,
    /// instead of ending the stream with the decoder's error, as it did for every stream until now
    /// and still does for a film. `total` is how many packets were thrown away since the start (the
    /// number of `LiveCounters.discardedAudioPackets`), `sinceStartMilliseconds` how long after the
    /// start of the load (the host's own, when it gave one) this one came, and `markedCorrupt`
    /// whether libavformat flagged **this packet** `AV_PKT_FLAG_CORRUPT`: a transmission error it
    /// saw itself. `false` says the demuxer saw nothing wrong and what is wrong lies in the bytes
    /// the server sent. Nothing of the packet's content is in it.
    ///
    /// Told for the first packet thrown away, then **at most once in ten seconds** (with the count
    /// so far), so that a channel with a bad stretch does not fill the host's log; and told once more,
    /// whatever came before, with the packet that **ends** the stream when more than 64 were lost
    /// within ten seconds - that packet is not thrown away (`total` stays at what it was) and the
    /// failure that follows is the decoder's own error.
    ///
    /// Live only, and only once the audio decoder has produced its first buffer: a packet it rejects
    /// before that is the join's (`skippedPackets`, which counts it), and a film is told nothing.
    case audioPacketDiscarded(total: Int, sinceStartMilliseconds: Int, markedCorrupt: Bool)
}
