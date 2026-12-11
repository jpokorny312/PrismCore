import Foundation
import AVFoundation
import CoreMedia
import Libavcodec
import Libavformat
import Libavutil

/// The software decode path (roadmap phase 7): demux with libavformat, decode
/// with libavcodec, render with `AVSampleBufferDisplayLayer` +
/// `AVSampleBufferAudioRenderer` under an `AVSampleBufferRenderSynchronizer`.
///
/// This is where sources go that AVPlayer's HLS-fMP4 pipeline cannot carry at
/// all — VP9/VP8, MPEG-2, MPEG-4 ASP, VC-1, interlaced H.264. Unlike the rest
/// of PrismCore, it is a *player*, not a service: there is no AVPlayer to hand a
/// URL to, so this type owns the transport and the clock.
///
/// ```swift
/// let pipeline = SoftwarePlaybackPipeline()
/// try pipeline.load(url: webmURL)          // synchronous; call off the main thread
/// // or, after a routing probe: try pipeline.load(probed: probedSource)
/// hostView.layer.addSublayer(pipeline.displayLayer!)
/// pipeline.play()
/// ```
///
/// ## Pacing, and why audio is not gated on video
///
/// Both renderers publish `isReadyForMoreMediaData` and both call back through
/// `requestMediaDataWhenReady`. The obvious loop — one cursor, paced on the
/// *video* renderer's readiness — is a classic pipeline trap: as soon
/// as video stops draining (a backgrounded app, a display layer off screen, a
/// decode that briefly outruns the queue) the gate never reopens, and audio
/// starves behind it even though its own renderer is begging for data. That is
/// audible as a dropout, and it is a coupling bug, not a throughput problem.
///
/// So the loop reads while *either* stream still wants data, decodes into two
/// small pending queues, and each renderer drains its own queue on its own
/// callback. Video being full therefore cannot stop audio from being read,
/// decoded and enqueued; the cost is that chasing audio past a full video queue
/// lets the video queue grow by roughly the container's interleave distance,
/// which a hard cap bounds (see `Pacing`). A pathological interleave stops reads
/// instead of growing memory — the honest failure. An independent
/// audio look-ahead cursor is the refinement this shape leaves room for.
///
/// ## Audio track switching
///
/// `selectAudioTrack(streamIndex:)` swaps the audio decoder mid-playback,
/// leaving the clock and the video renderer untouched (issue #35). The new
/// decoder is built *before* the old one is torn down — a track whose decoder
/// can't open leaves the current track playing rather than leaving silence —
/// and the demuxer is then rewound to the clock's present so the new track
/// starts where the listener is, not where the read cursor had run ahead to.
/// The rewind re-reads video the renderer already holds; those frames are
/// dropped by timestamp instead of re-enqueued, which is what keeps the video
/// path a bystander. On a source that refuses the rewind (no index), the new
/// track joins at the read position instead — a gap of the queue's look-ahead,
/// which beats refusing the switch.
///
/// ## Live sources
///
/// A pipeline built with a `LiveTuning` plays a channel instead of a film. It
/// changes these things and nothing else: the open's analysis caps (for its own
/// opens; the probe's come from `SourceProbe.openDetached(live:)`), the video
/// decoder's low-delay flag and CPU slice threads, what happens to the packets
/// a join cannot decode (video before the first keyframe is not fed to the
/// decoder; invalid audio is dropped while the audio decoder has not yet
/// produced a buffer — after that an error is an error), how a probe's
/// context is adopted (an input that cannot seek is read on from where the
/// probe left it, neither rewound nor opened a second time), and — the second
/// half of the live work — the start and the feed loop:
///
/// - **The clock does not start at the first picture** but when decoded audio
///   covers it (`LiveTuning.Gate`), because a live multiplex carries the audio
///   later than the picture of the same timestamp. The reader keeps reading
///   while the clock is held, up to a cap on the pictures it holds. It starts at
///   a picture's time and at no other: with both tracks and no picture yet, the
///   gate holds, and the first picture starts the clock.
/// - **`play()` and `pause()` act from the caller's thread.** The feed queue of
///   a live source sits inside `av_read_frame` and would serve them after half a
///   second of audio has come in; for a film they go through the feed queue as
///   they always did.
/// - **The feed loop sleeps** (`LiveTuning.pumpBackoffMilliseconds`) when it has
///   nothing to read, and queues `LiveTuning.videoDepth` pictures, not 6.
/// - **The moments of a start are reported** as `LiveEvent`s - and the one thing
///   that can happen after it, VideoToolbox failing and the video decoder going on
///   in software (`LiveEvent.decoderFellBackToCPU`) - and the memory the decoded
///   pictures take is readable (`pendingVideoBytes`, `decodedFootprint`).
///
/// A `seek` is not a live operation (a live source cannot go back), but one does
/// happen: a renderer's recovery re-feeds the renderers from where the reader is.
/// Its end gives the clock back without overriding a `play()` or `pause()` that
/// came meanwhile (they do not wait for the feed queue), and without starting a
/// clock the start gate is holding (`finishLiveSeek`).
///
/// `live: nil` is the film path of every release before, byte for byte: no
/// gate, no event, no sleep, no lock the film path did not take before.
///
/// ## Not here yet
///
/// Subtitle rendering belongs to the host: poll `activeSubtitleCues` for an
/// overlay. Bitmap subtitles and external subtitle files are not selected here.
/// `.ended` fires from a synchronizer
/// boundary at the last presentation end — when the speaker has finished the
/// last buffer, not when it was enqueued.
public final class SoftwarePlaybackPipeline: @unchecked Sendable {

    // MARK: - Public surface

    public enum State: String, Sendable, Equatable {
        case idle
        case loading
        case paused
        case playing
        /// The renderers have played out the last decoded buffer.
        case ended
        case failed
    }

    public enum Failure: Error, CustomStringConvertible {
        case alreadyLoaded
        case notLoaded
        /// The container has no stream this path can decode.
        case noDecodableStream
        /// A renderer kept failing after being flushed and re-primed.
        case rendererFailed
        /// A live join waited for a keyframe that carries the parameter sets (SPS and
        /// PPS; VPS too for HEVC) and none came within `LiveTuning.parameterSetWaitMilliseconds`
        /// of the first video packet, or within the start budget's deadline
        /// (`LiveTuning.startBudgetMilliseconds`): the stream's probe found none either, so a
        /// decoder started anywhere else would be started blind. **Live only.** The
        /// real cause of "no picture", said before the host's own picture limit
        /// reports a timeout that names none.
        case noParameterSets

        public var description: String {
            switch self {
            case .alreadyLoaded: return "pipeline is single-use — make a new one per load"
            case .notLoaded: return "load(url:) has not run"
            case .noDecodableStream: return "no decodable video or audio stream in the source"
            case .rendererFailed: return "a renderer failed repeatedly; flushing and re-priming did not recover it"
            case .noParameterSets: return "no parameter sets in the first seconds of the picture"
            }
        }
    }

    /// Queue depths, in decoded buffers.
    ///
    /// Small on purpose: these queues exist to decouple the two renderers'
    /// drain schedules, not to buffer playback (the renderers do that
    /// themselves, and a deep queue here only delays a seek's flush).
    struct Pacing {
        /// ~0.25 s at 24 fps.
        var videoDepth = 6
        /// ~0.5–0.7 s of audio, depending on the codec's frame size. Deeper than
        /// video because audio dropouts are far more noticeable than a late
        /// frame, so this is the queue that should be able to ride out a stall.
        var audioDepth = 24
        /// Multiple of the depth at which reads stop even though the other
        /// stream still wants data. Bounds the "chasing audio past a full video
        /// queue" case above.
        var hardCapMultiplier = 4
        /// Bytes of decoded video the pending queue may hold, whatever the
        /// frame count says. Frames are not a unit of memory: 24 pending
        /// frames is 3 MB of 480p and 600 MB of 4K P010, and the frame-count
        /// cap alone let a UHD source chase audio straight into a jetsam kill.
        /// 64 MB is ~5 frames of 4K 10-bit, ~20 of 1080p — enough to decouple
        /// the renderers, which is all this queue is for.
        var maxPendingVideoBytes = 64 << 20
        /// How much content a seek may decode-and-discard before it gives up
        /// on landing at the target and shows from the keyframe instead.
        var maxSeekDiscardSeconds = 2.0
        /// **Live only.** The compressed picture packets the feed loop may set
        /// aside, in bytes and in seconds of picture, once the decoded queue above
        /// is full, so that it can go on reading for the sound
        /// (`DeferredVideoQueue`). A film never uses it. `DeferredVideoQueue.Settings.off`
        /// is the loop without it: a full picture queue stops the reader.
        var deferredVideo = DeferredVideoQueue.Settings()
    }

    /// Called whenever `state` changes. Set before `load`. On the feed queue,
    /// with one exception: the two changes a **live** source's `play()` and
    /// `pause()` make (`.playing`, `.paused`) are reported on the thread of the
    /// call that made them, after the pipeline's locks are let go, because a live
    /// `play()` does not wait for the feed queue (`playLive`). So a `stop()` on
    /// another thread can overtake such a report: a `.playing` can arrive after
    /// the `.idle` that `stop()` reported, while `state` itself already says
    /// `.idle`; a host that must not act on it reads `state` (or keeps a
    /// generation of its own) when the call arrives. `stop()` does not clear
    /// this closure: one that holds the host strongly makes a cycle until the
    /// host lets go of the pipeline - capture the host weakly.
    public var onStateChange: (@Sendable (State) -> Void)?

    /// The moments of a live start (`LiveEvent`), for the host's log and its
    /// start-time measurements. Set before `load`. Never called for a film.
    ///
    /// **Threads.** On whichever thread the event happens: the feed queue for
    /// most (the video decoder's fall back to the CPU too: it is reported from
    /// inside the decode call); the caller's thread for what `play()` itself
    /// does (a live `play()` starts the clock from there); and a global dispatch
    /// queue's thread when the gate's timer is what starts it. So the closure may
    /// run on any thread, concurrently with the host's own calls, and must be
    /// thread-safe and quick — it is called in the middle of the feed loop. **It
    /// is never called while the pipeline holds one of its locks** (`stateLock`,
    /// the gate's): it may read `state`, `pendingVideoBytes` and the rest. It
    /// must not call `stop()` or the synchronous `load` (it may be running on the
    /// feed queue).
    ///
    /// **After `stop()`.** A `stop()` on another thread can overtake the report
    /// of what a live `play()` or the gate's timer did a moment before: the gate
    /// decides under its lock and the event goes out after it, so a
    /// `clockStarted` can still arrive after `stop()` has returned. The clock and
    /// `state` are right; only the report is late. A host that must not act on it
    /// (a player that tells its screen) drops it by a generation of its own.
    /// `stop()` does not clear this closure either (see `onStateChange`).
    public var onLiveEvent: (@Sendable (LiveEvent) -> Void)?

    public var state: State {
        stateLock.withLock { storedState }
    }

    /// Bytes of decoded video the feed loop holds for the display layer — the
    /// pictures that are waiting, not the ones the renderer already has. It is
    /// what the pipeline's own caps compare (64 MB, and the gate's `holdBytes`
    /// while the clock is held), published for a live pipeline's memory guard.
    ///
    /// Readable from any thread, at any time: it is a number the feed loop
    /// publishes under a lock of its own, never the queue itself, so reading it
    /// neither waits for the network nor for a `stop()`. `0` after `stop()`, and
    /// `0` for a **film**, which publishes nothing (its feed loop takes no lock
    /// for it).
    public var pendingVideoBytes: Int {
        heldPictures?.pendingBytes ?? 0
    }

    /// What the pipeline knows it holds in decoded pictures: the pending ones,
    /// or — on the CPU route, whose conversion pool keeps
    /// `PixelBufferTransfer.minimumBufferCount` buffers allocated whether or not
    /// a picture is in them — that floor, whichever is larger. A **lower bound**
    /// of what the decoder side takes, not what the system counts: the pictures
    /// the renderers hold and the pool's buffers beyond its floor are not in it.
    /// Readable from any thread like `pendingVideoBytes`; `0` for a film.
    public var decodedFootprint: Int {
        heldPictures?.footprintBytes ?? 0
    }

    /// The counters of a live pipeline (`LiveCounters`): what it counted about its
    /// sound and about the reader standing still for the picture while the sound
    /// wanted more. Written on the feed queue and published under a lock of their
    /// own like `pendingVideoBytes`, so it is readable from any thread, at any time,
    /// without waiting for the network. **A read starts the window of
    /// `audioAheadMinMilliseconds` over.** All zeros for a film, which counts
    /// nothing and takes no lock for it.
    public var liveCounters: LiveCounters {
        counterGauge?.read() ?? .zero
    }

    /// Master-clock time, i.e. the presentation time being rendered. On the
    /// source's own axis (the pipeline never rebases timestamps to zero).
    public var currentTime: CMTime {
        timeline.currentTime
    }

    /// Whole-source duration in seconds — **what the pipeline currently
    /// knows**, not a constant. `nil` until `load`, and possibly for a while
    /// after: a container can withhold its duration (a Matroska written to a
    /// pipe carries none, and libavformat does not estimate one for it), in
    /// which case this becomes non-`nil` the moment the knowledge arrives —
    /// at the latest on EOF, when the last timestamp read *is* the duration.
    /// A host that copies this once at load keeps the `nil` forever; re-read
    /// it alongside the position (#58). Stays `nil` only for sources that
    /// genuinely have no end (live ingests).
    public var durationSeconds: Double? {
        stateLock.withLock { storedDurationSeconds }
    }

    /// The pipeline's own output level, `0…1`. Scales the audio renderer, not
    /// the device — a host's volume drag has no honest system-level lever, so
    /// this is the same contract AVPlayer's `volume` offers.
    public var volume: Float {
        get { (audioSink as? AudioRendererSink)?.renderer.volume ?? 1 }
        set { (audioSink as? AudioRendererSink)?.renderer.volume = max(0, min(1, newValue)) }
    }

    /// The layer to put in the host's view hierarchy. `nil` when the pipeline
    /// was built with injected sinks (tests).
    public var displayLayer: AVSampleBufferDisplayLayer? {
        (videoSink as? DisplayLayerVideoSink)?.layer
    }

    /// What each decoder ended up doing, for diagnostics: which route the video
    /// took (VideoToolbox zero-copy vs CPU) and the audio's output format.
    public var routeDescription: String {
        [videoDecoder?.routeDescription, audioDecoder?.routeDescription]
            .compactMap { $0 }
            .joined(separator: "; ")
    }

    /// The probe's description of the loaded source — the same facts
    /// `SourceProbe` reports for routing (tracks with language/title/channels,
    /// chapters, subtitle streams), read off this pipeline's own context at
    /// `load`. `nil` before `load`.
    ///
    /// This is the enumeration half of track selection: a host transport lists
    /// `sourceInfo.audioTracks` (or `selectableAudioTracks`, already filtered
    /// to what this build can decode) and drives `selectAudioTrack` with the
    /// entry's `streamIndex`.
    public var sourceInfo: SourceInfo? {
        stateLock.withLock { storedSourceInfo }
    }

    /// The audio tracks `selectAudioTrack(streamIndex:)` will accept: every
    /// audio stream this build has a decoder for, in stream order. A track in
    /// `sourceInfo.audioTracks` but not here exists in the container and cannot
    /// be played by this build — worth showing disabled, not hiding.
    public var selectableAudioTracks: [AudioTrackInfo] {
        stateLock.withLock { storedSelectableAudioTracks }
    }

    /// The source stream index of the audio track currently feeding the
    /// renderer — the selection a host's audio menu marks. `nil` when the
    /// source has no decodable audio (or before `load`).
    public var selectedAudioStreamIndex: Int? {
        stateLock.withLock {
            storedSelectedAudioStreamIndex >= 0 ? Int(storedSelectedAudioStreamIndex) : nil
        }
    }

    /// Embedded text tracks supported by the same converter as HLS. Bitmap
    /// tracks remain in `sourceInfo` but are not selectable on this surface.
    public var selectableSubtitleTracks: [SubtitleTrackInfo] {
        stateLock.withLock { storedSourceInfo?.textSubtitleTracks ?? [] }
    }

    /// `nil` means Off, including initially. Stream indices belong to the source.
    public var selectedSubtitleStreamIndex: Int? {
        stateLock.withLock { storedSelectedSubtitleStreamIndex }
    }

    /// Poll alongside `currentTime` to draw (or clear) a host subtitle overlay.
    /// Times use the source axis, like this pipeline's clock. Text is WebVTT
    /// payload with optional inline tags, not an attributed string. Reading this
    /// never waits for demux I/O. Cues expire even when no more packets arrive.
    /// Already shifted by `subtitleDelaySeconds`.
    public var activeSubtitleCues: [TimedTextCue] {
        guard let index = selectedSubtitleStreamIndex else { return [] }
        let delay = subtitleDelaySeconds
        return subtitleCues.active(streamIndex: index, at: CMTimeGetSeconds(currentTime) - delay)
            .compactMap { $0.delayed(by: delay) }
    }

    /// The offset `activeSubtitleCues` is shifted by, in seconds. Positive
    /// values show text later. Range: -10...10 seconds.
    public var subtitleDelaySeconds: Double { stateLock.withLock { storedSubtitleDelaySeconds } }

    /// Shift subtitle text against the picture. Unlike the audio offset this
    /// needs no flush: the store keeps cues on the source axis and the shift
    /// is applied when they are read, so the next `activeSubtitleCues` poll
    /// already carries it. A non-finite value becomes zero.
    ///
    /// A negative offset shows a cue before the demuxer's look-ahead may have
    /// reached it; text further ahead than that appears late until the feed
    /// catches up.
    public func setSubtitleDelaySeconds(_ seconds: Double) {
        let value = SubtitleDelay.normalized(seconds)
        stateLock.withLock { storedSubtitleDelaySeconds = value }
    }

    /// Select embedded text or `nil` for Off. Conversion runs as packets arrive
    /// for every supported text track, so switching needs no A/V flush or seek,
    /// including while paused. Completion runs on the feed queue; dispatch to
    /// the main queue for UI work and do not call synchronous load/stop from it.
    public func selectSubtitleTrack(
        streamIndex: Int?, completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        feedQueue.async { [self] in
            guard !stopped, storedStateIsResumable,
                  streamIndex == nil || selectableSubtitleTracks.contains(where: { $0.streamIndex == streamIndex })
            else { completion?(false); return }
            stateLock.withLock { storedSelectedSubtitleStreamIndex = streamIndex }
            completion?(true)
        }
    }

    // MARK: - Collaborators

    private let videoSink: VideoSampleSink
    private let audioSink: AudioSampleSink
    private let timeline: RenderTimeline
    private let pacing: Pacing
    private let allowHardwareDecode: Bool
    /// The live source's tuning, `nil` for a film. Immutable for the life of the
    /// pipeline: two pipelines in one process (a channel and a film) never share
    /// a setting, which is the reason it is an instance value and not a global.
    private let live: LiveTuning?
    /// The depth of the video queue: a live tuning's own (`LiveTuning.videoDepth`,
    /// at least 1), else `Pacing`'s — which is what a film has always used.
    private let videoDepthSetting: Int
    /// Live only: when the clock may start. `nil` for a film, which has no
    /// start to gate and is never asked about one.
    private let startGate: LiveStartGate?
    /// Live only: the decoded-picture numbers the host may read. `nil` for a film.
    private let heldPictures: HeldPictureGauge?
    /// Live only: what the pipeline counted about its sound and its reader
    /// (`liveCounters`), counting on `timing.now`. `nil` for a film.
    private let counterGauge: LiveCounterGauge?
    /// Time, behind a seam: the gate's timer and the feed loop's sleep.
    private let timing: Timing
    /// Live only: this start's part in the process's libav log tap (`LibavPipelineScope`,
    /// `SoftwarePlaybackPipeline+LibavTap.swift`). `nil` for a film, always. Feed-queue state.
    var libavScope: LibavPipelineScope?

    /// The things this pipeline asks the clock of the world for. A seam
    /// because a test cannot wait for a gate's 1.5 s, or measure whether a loop
    /// slept, without it; the shipping value is `real`.
    struct Timing {
        /// Run `work` after `milliseconds`, on any thread.
        var after: (_ milliseconds: Int, _ work: @escaping @Sendable () -> Void) -> Void
        /// Sleep the calling thread for `milliseconds`.
        var pause: (_ milliseconds: Int) -> Void
        /// The monotonic clock, in nanoseconds: `DispatchTime.now().uptimeNanoseconds`,
        /// the clock a host takes the start of a load on (`load(probed:...loadStartedAt:)`)
        /// and the one the start budget's deadline is kept on. A default, so that a seam
        /// that sets only the two above (a test's) keeps the real clock.
        var now: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

        static let real = Timing(
            after: { milliseconds, work in
                DispatchQueue.global(qos: .userInitiated)
                    .asyncAfter(deadline: .now() + .milliseconds(milliseconds), execute: work)
            },
            pause: { milliseconds in
                Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
            }
        )
    }

    /// Everything below — the demuxer, the decoders, the pending queues — is
    /// touched only on this serial queue, which is also the queue both renderers
    /// call back on. That is the whole concurrency story: no locks around
    /// libav* state, because there is only ever one thread in it.
    private let feedQueue = DispatchQueue(label: "cz.aether.prismcore.software.feed", qos: .userInitiated)
    /// The offset audio is being enqueued with, in seconds. Positive values
    /// present audio later. Range: -2...2 seconds. Changeable while playing —
    /// see `setAudioDelaySeconds(_:completion:)`.
    ///
    /// Under `stateLock` rather than feed-queue confined: the feed queue
    /// writes it, and the host reads it from wherever its lip-sync control
    /// lives.
    public var audioDelaySeconds: Double { stateLock.withLock { storedAudioDelaySeconds } }

    private let stateLock = NSLock()
    private var storedAudioDelaySeconds: Double = 0
    private var storedSubtitleDelaySeconds: Double = 0
    private var storedState: State = .idle
    private var storedDurationSeconds: Double?
    private var storedSourceInfo: SourceInfo?
    private let subtitleCues = SoftwareSubtitleCueStore()
    private var storedSelectedSubtitleStreamIndex: Int?
    private var storedSelectableAudioTracks: [AudioTrackInfo] = []
    /// Mirror of `audioStreamIndex` (feed-queue state) for cross-thread reads.
    private var storedSelectedAudioStreamIndex: Int32 = -1
    public var audioDelivery: AudioDelivery {
        stateLock.withLock {
            guard let info = storedSourceInfo else { return .pending }
            if info.audioTracks.isEmpty { return .noAudioInSource }
            return storedSelectedAudioStreamIndex >= 0 ? .decoded : .unavailable
        }
    }

    // MARK: - Feed-queue state

    private var input: UnsafeMutablePointer<AVFormatContext>?
    private var packet: UnsafeMutablePointer<AVPacket>?
    /// The guard `input`'s blocking reads were CREATED with — an adopted
    /// context brings the probe's, a self-opened one gets its own before the
    /// open (see `ReadInterruptGuard` for why it cannot be added later). Under
    /// `stateLock` rather than feed-queue confined because `stop()` trips it
    /// from the caller's thread, *before* it can get onto the feed queue: the
    /// queue may be blocked inside a read against a server that stopped
    /// answering, and the trip is what brings that read back.
    private var interruptGuard: ReadInterruptGuard?
    /// Where an adopted context came from, kept alive until teardown: the
    /// guard's callback holds an unretained pointer and `ProbedSource` is what
    /// owns the guard on that path.
    private var adoptedSource: ProbedSource?
    private var videoDecoder: SoftwareVideoDecoder?
    private var audioDecoder: SoftwareAudioDecoder?
    private var videoStreamIndex: Int32 = -1
    private var audioStreamIndex: Int32 = -1
    /// How the selected video stream's packets are scanned for NAL units
    /// (`AnnexBScan`), `nil` for a codec that has none to look into. Set in
    /// `makeDecoders`.
    private var videoScanCodec: AnnexBScan.Codec?

    /// A live join is still in progress (`LiveTuning.skipUndecodableBeforeFirstKeyframe`).
    /// Video: no packet has reached the decoder yet that it could start from —
    /// every video packet up to the first one flagged as a keyframe is skipped.
    /// Audio: the decoder has not produced its first buffer yet, so a packet it
    /// rejects as invalid is dropped. Both only ever go from `true` to `false`
    /// (set in `makeDecoders`, feed-queue confined); a film never has either.
    private var joiningVideo = false
    private var joiningAudio = false
    /// The audio decoder has produced a buffer: **from here** a packet it cannot decode is
    /// thrown away within a budget instead of ending the stream (`decodeAudioAfterTheJoin`; live
    /// only). Not the same as `!joiningAudio`: a join that gave up (64 packets) is no stream
    /// whose audio has started, and its next rejected packet is the error. Set by the first
    /// buffer (`acceptAudio`), never cleared (a track switch is not a join). Feed-queue confined.
    private var audioHasStarted = false
    /// What the budget of those packets has seen (`AudioDropLedger`). Feed-queue confined.
    private var audioDropLedger = AudioDropLedger()
    /// The rejection that spent the budget: the stream ended with it. Both renderers ask for
    /// samples on the feed queue, so a second pass of the feed loop can already be queued when
    /// `fail` runs; it meets the next audio packet and ends the same way - with this error, without
    /// telling the host a second time and without decoding more. (A pipeline is loaded once: this is
    /// never cleared.) Feed-queue confined.
    private var audioDropEndedWith: FFmpegError?
    /// The video join must start on a keyframe packet that **carries the parameter
    /// sets**: the stream is H.264 or HEVC, its probe left no extradata (the analysis
    /// ended before the first parameter sets came), and the tuning's wait is on
    /// (`LiveTuning.parameterSetWaitMilliseconds`). A decoder started on a keyframe
    /// that has none has never seen them. Set in `makeDecoders`; a film never has it.
    private var joinNeedsParameterSets = false
    /// When the first video packet of the join came, on `timing.now`'s clock: what the
    /// wait for parameter sets is counted from. `nil` until that packet comes (and
    /// again when the join is armed anew).
    private var parameterSetWaitStartedAt: UInt64?
    /// Live H.264 only: the decoder's route was decided by the stream's SPS
    /// (`routeByParameterSets`), from the extradata when the decoder was made or else from
    /// the first packet it is given. Decided once; a stream whose SPS could not be read
    /// never is, and goes on as it always did.
    private var routedByParameterSets = false
    /// What was decided, until it is said (`reportRoute`): the extradata's decision is made at
    /// the load and said with the first packet, right behind `firstAccessUnit`.
    private var pendingRouteEvent: LiveEvent?
    /// The most invalid audio packets a join may drop. A join costs the packet or
    /// two that begin mid-frame; an audio stream that goes on being rejected is
    /// not joining, it is broken, and it must fail like a film's would instead
    /// of playing silently.
    private static let maxDroppedAudioPackets = 64
    /// What the join did not feed to a decoder, under `stateLock` because a host
    /// or a test reads it from another thread.
    private var storedSkippedVideoPackets = 0
    private var storedDroppedAudioPackets = 0
    /// Of the skipped video packets, the keyframes the join passed over because they
    /// carried no parameter sets (`joinNeedsParameterSets`): the one case in which the
    /// rule before them would have started. Under `stateLock`, like the two above.
    private var storedSkippedForParameterSets = 0
    /// When the load began, on `timing.now`'s clock: the host's own start of it when
    /// it gave one (`load(probed:...loadStartedAt:)`), else this pipeline's. What the
    /// start budget's deadline is counted from. Feed-queue confined, set by `load`.
    private var loadStartReference: UInt64 = 0

    /// What a live start has told the host so far (`LiveEvent`): each of these
    /// goes from `false` to `true` once, on the feed queue, and never for a film.
    private var reportedFirstStartablePacket = false
    private var reportedFirstAccessUnit = false
    private var reportedFirstPictureDecoded = false
    private var reportedFirstPictureEnqueued = false
    private var reportedSkippedPackets = false
    private var reportedSkippedForParameterSets = false
    /// Audio buffers that reached the renderer behind a running clock, until the
    /// first one in time (`LiveEvent.audioLate`); `audioLateSettled` once that
    /// buffer has come and the run, if there was one, has been reported.
    private var lateAudioBuffers = 0
    private var audioLateSettled = false

    private var pendingVideo: [CMSampleBuffer] = []
    /// Decoded bytes held in `pendingVideo`, kept alongside so the byte cap
    /// is one comparison rather than a walk of the queue per packet. Feed-queue
    /// state; a live pipeline publishes it for the host through `heldPictures`
    /// (`pendingVideoBytes`).
    private var heldVideoBytes = 0
    /// What the newest queued picture cost, for the pool floor of
    /// `decodedFootprint`. Live only.
    private var lastVideoFrameBytes = 0
    /// Live only: picture packets that were read while the decoded queue above was
    /// full and are kept compressed, in order, until it has room again, so that the
    /// reader can go on to the sound behind them (`DeferredVideoQueue`, which says
    /// what it promises). Feed-queue state. **Empty for a film, always**: a film's
    /// feed loop neither reads nor writes it.
    private var deferredVideo: DeferredVideoQueue
    /// Live only: whether the last pass of the feed loop found the clock held by
    /// the start gate - what decides which cap a picture packet is set aside at
    /// (`decodedQueueIsFull`). Feed-queue state, written by `pump()` alone.
    private var clockIsHeld = false
    /// Live only: what the last report to the counters said about the reader
    /// (`noteReaderHeld`), so that the counters' lock is taken only when the
    /// answer changes. Feed-queue state.
    private var reportedHeldByVideoCap = false
    private var reportedDeferredLimitHit = false
    private var pendingAudio: [CMSampleBuffer] = []
    /// Set while the system reports memory pressure: the pending window
    /// shrinks to the minimum that still decouples the renderers, and the
    /// pixel pool is flushed of its idle buffers. Restored on `.normal`.
    private var underMemoryPressure = false
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// The synchronizer boundary that turns "last buffer enqueued" into
    /// "last buffer played" — `.ended` fires from it, not from the enqueue.
    private var endObserver: Any?
    private var endGeneration: UInt64 = 0
    /// End (PTS + duration) of the newest audio buffer handed to the sink,
    /// and of the newest video frame — the later of the two is where the
    /// presentation actually ends.
    private var lastEnqueuedAudioEnd: CMTime = .invalid
    private var lastEnqueuedVideoEnd: CMTime = .invalid
    /// Renderer-failure recoveries in the current window, so a renderer that
    /// fails on every re-prime ends the session instead of looping forever.
    private var rendererRecoveries: [ContinuousClock.Instant] = []

    private var reachedEOF = false
    /// EOF reached but the frame-threaded video decoder still holds frames.
    /// They come out one per pump iteration, under the byte cap, instead of
    /// all at once — a full drain of a 4K tail into a blocked sink is exactly
    /// the allocation burst the cap exists to prevent.
    private var videoTailPending = false
    private var stopped = false
    /// The furthest packet end (PTS + duration, seconds) the demuxer has seen
    /// — the duration-of-record for a container that never states one (#58).
    /// Feed-queue confined, like the rest of the demux state; a seek can only
    /// lower the current position, never this maximum.
    private var maxSeenPacketEndSeconds: Double = 0
    /// The newest video PTS handed to the sink — where the renderer's picture
    /// horizon is. A track switch rewinds the demuxer to the clock's present,
    /// so the video decoder re-emits frames the renderer already holds; this
    /// is the watermark that identifies them.
    private var lastEnqueuedVideoPTS: CMTime = .invalid
    /// Set by a track switch: drop re-decoded video up to and including this
    /// PTS (the renderer already has it), cleared once a frame passes it.
    private var discardVideoUpTo: CMTime = .invalid
    /// Set by a track switch: drop audio that ends at or before this time —
    /// the rewind lands on a keyframe *before* the clock's present, and audio
    /// from that gap would either be dropped late by the renderer (playing) or
    /// worse, played as a stale burst (paused). Cleared once a buffer crosses it.
    private var discardAudioBefore: CMTime = .invalid
    /// False until the master clock has been parked on the first decoded
    /// buffer's timestamp. Cleared by a seek, which re-anchors on the first
    /// buffer after it.
    private var clockAnchored = false
    private var anchorTime: CMTime = .zero
    /// The PTS of the first frame decoded inside a seek's discard window —
    /// how far before the target the keyframe landed. Bounds the window: past
    /// `Pacing.maxSeekDiscardSeconds` of discarded content the frames are
    /// shown from the keyframe instead of thrown away (see `acceptVideo`).
    private var seekDiscardOrigin: CMTime?
    /// True while the discard window belongs to a seek (bounded), false for a
    /// track switch's (unbounded — those frames are on screen already).
    private var discardIsBounded = false

    /// Seek coalescing. Bumped on the CALLER's thread by every `seek(to:)`, so
    /// a seek block that runs later can tell it has been superseded and skip
    /// the flush-and-refill the next block is about to redo.
    private let seekLock = NSLock()
    private var seekGeneration: UInt64 = 0

    // MARK: - Init

    /// The shipping configuration: a real display layer, audio renderer and
    /// synchronizer.
    /// - Parameter live: a live source's tuning (`LiveTuning`), or `nil` for a
    ///   film — the behaviour of every release before it existed.
    public convenience init(
        allowHardwareDecode: Bool = true, audioDelaySeconds: Double = 0, live: LiveTuning? = nil
    ) {
        let video = DisplayLayerVideoSink()
        let audio = AudioRendererSink()
        self.init(
            videoSink: video,
            audioSink: audio,
            timeline: SynchronizerTimeline(),
            allowHardwareDecode: allowHardwareDecode,
            audioDelaySeconds: audioDelaySeconds,
            live: live
        )
    }

    // Injecting the FFmpeg call lets tests refuse a seek without network timing.
    private let demuxSeek: (UnsafeMutablePointer<AVFormatContext>, Int64) -> Int32

    /// Injected seam — the constructor tests use. See `SampleBufferSinks.swift`
    /// for why the boundary sits here.
    init(
        videoSink: VideoSampleSink,
        audioSink: AudioSampleSink,
        timeline: RenderTimeline,
        pacing: Pacing = Pacing(),
        allowHardwareDecode: Bool = true,
        audioDelaySeconds: Double = 0,
        live: LiveTuning? = nil,
        timing: Timing = .real,
        demuxSeek: @escaping (UnsafeMutablePointer<AVFormatContext>, Int64) -> Int32 = { input, target in
            avformat_seek_file(input, -1, Int64.min, target, target, AVSEEK_FLAG_BACKWARD)
        }
    ) {
        self.demuxSeek = demuxSeek
        self.live = live
        self.timing = timing
        self.videoDepthSetting = live.map { max(1, $0.videoDepth) } ?? pacing.videoDepth
        self.startGate = live.map { LiveStartGate(tuning: $0.gate) }
        self.heldPictures = live == nil ? nil : HeldPictureGauge()
        let counterGauge = live == nil ? nil : LiveCounterGauge(now: timing.now)
        self.counterGauge = counterGauge
        // A film's queue is the switched-off one, and its feed loop never asks it anything.
        // A live one tells the counters what it holds after every change (`LiveCounters.deferredPackets`...).
        self.deferredVideo = DeferredVideoQueue(
            live == nil ? .off : pacing.deferredVideo, observer: counterGauge?.queueObserver)
        self.videoSink = videoSink
        self.audioSink = audioSink
        self.timeline = timeline
        self.pacing = pacing
        self.allowHardwareDecode = allowHardwareDecode
        self.storedAudioDelaySeconds = AudioDelay.normalized(audioDelaySeconds)
    }

    deinit {
        // Best effort: a pipeline dropped without stop() still must not leak an
        // AVFormatContext. Safe to run here because deinit means nothing else
        // holds a reference, so no feed-queue work can be in flight.
        teardown()
    }

    // MARK: - Transport

    /// Open the source, pick streams, build decoders, and decode enough to park
    /// the master clock on the first frame. Synchronous — call it off the main
    /// thread, like `HLSRemuxer.run()`.
    ///
    /// The open is bounded (`SourceOpenTuning.probeBudget`): a server that
    /// accepts the connection and then starves the reads would otherwise pin
    /// the caller inside `avformat_open_input` for as long as the socket lives,
    /// with no error and no way for the host to give up. On expiry this throws.
    /// - Parameter startAt: where playback should begin, on the source's own
    ///   axis. Seeked BEFORE the first frame is decoded: a resume that loads at
    ///   the head and then seeks pays for a keyframe's worth of decode it
    ///   throws straight away, and shows the wrong picture for that long.
    ///   `nil` (or zero) starts at the head.
    public func load(url: URL, httpHeaders: [String: String] = [:], startAt: CMTime? = nil, coordinatedHTTP: Bool = false) throws {
        try load(startAt: startAt, audioStreamIndex: nil) {
            try openInput(url: url, httpHeaders: httpHeaders, coordinatedHTTP: coordinatedHTTP)
        }
    }

    /// Adopt the context a routing probe already opened, instead of opening
    /// the source a second time. The same handover `PrismCoreSession(probed:)`
    /// does, for the same reason: over a network the second open is a real
    /// round trip and a real download inside the wait the user is watching —
    /// and the *context* has to travel, not merely the probe's conclusions,
    /// because `avformat_find_stream_info` fills state the decoders need (see
    /// `ProbedSource`).
    ///
    /// A `ProbedSource` whose context was already taken (handed to a session
    /// that then declined, say) falls back to a fresh open of `probed.url`, so
    /// the call never fails for a reason the host cannot see.
    ///
    /// - Parameter audioStreamIndex: the audio track the host wants, as the
    ///   source stream index (`AudioTrackInfo.streamIndex` out of
    ///   `probed.info.audioTracks`). It beats libavformat's `av_find_best_stream`,
    ///   whose answer varies with what a short analysis happened to see — a
    ///   live multiplex lists its languages in the PMT order the host chose
    ///   from. An index that is not an audio stream of this source is ignored
    ///   and the best stream plays, as it always did; the caller is not told
    ///   here, `selectedAudioStreamIndex` says what was chosen. `nil`: the best
    ///   stream, as for every film.
    /// - Parameter loadStartedAt: **live only** - when the host began the load that
    ///   this call is the second half of (its probe was the first), on the monotonic
    ///   clock the pipeline reads: `DispatchTime.now().uptimeNanoseconds`. The start
    ///   budget (`LiveTuning.startBudgetMilliseconds`) is counted from it, because
    ///   the host's own limit for "no picture yet" is - and the probe's 2 to 2.5 s
    ///   are inside that limit. `nil`: the budget is counted from this call. A film,
    ///   and a tuning with no budget, ignore it.
    public func load(
        probed: ProbedSource, startAt: CMTime? = nil, audioStreamIndex: Int? = nil,
        loadStartedAt: UInt64? = nil
    ) throws {
        try load(startAt: startAt, audioStreamIndex: audioStreamIndex, loadStartedAt: loadStartedAt) {
            if let adopted = probed.consumeContext() {
                try adoptInput(adopted, from: probed)
            } else {
                try openInput(url: probed.url, httpHeaders: probed.httpHeaders,
                              coordinatedHTTP: probed.interruptGuard.usesCoordinatedHTTP)
            }
        }
    }

    private func load(
        startAt: CMTime?, audioStreamIndex: Int?, loadStartedAt: UInt64? = nil,
        opening open: () throws -> Void
    ) throws {
        try feedQueue.sync {
            guard input == nil, !stopped else { throw Failure.alreadyLoaded }
            // Live only: a film has no start budget, and reads no clock for one.
            loadStartReference = live == nil ? 0 : (loadStartedAt ?? timing.now())
            joinNeedsParameterSets = false
            parameterSetWaitStartedAt = nil
            setState(.loading)
            if live != nil { beginLibavScope(now: timing.now) }
            do {
                try open()
                try makeDecoders(audioStreamIndex: audioStreamIndex)
                if let startAt, startAt.isValid, startAt > .zero, let input {
                    // Before priming, not after: the head keyframe would be
                    // decoded, shown, and thrown away by the seek. A source
                    // that refuses the seek (no index) simply starts at the
                    // head — the same degradation `seek(to:)` accepts.
                    if seekDemuxer(input, to: startAt) {
                        beginDiscarding(upTo: startAt)
                    }
                }
                // Prime only as far as the first frame: park the clock on it
                // and hand it to the layer, so the host has a picture before
                // it ever calls play(). The rest of the queue depth fills on
                // the renderers' own pull — `load` returning a decode-window
                // later than it has to is latency the user sees on every open.
                try pumpUntilAnchored()
                startRequestingSamples()
                observeRendererFailures()
                installMemoryPressureSource()
                setState(.paused)
                feedQueue.async { [weak self] in self?.pump() }
            } catch {
                teardown()
                setState(.failed)
                throw error
            }
        }
    }

    /// Start (or resume) playback.
    ///
    /// A film's `play()` goes through the feed queue, so one made while `load` is
    /// still running waits behind it and takes effect when it has finished. **A
    /// live source's does not wait for anything** (`playLive`): it acts on the
    /// caller's thread, and so finds a pipeline that is still `.loading` in a state
    /// it cannot play from and **does nothing** — the call is lost, not queued. Call
    /// it once `load` has returned; a host plays after its own "ready", which is
    /// when that is.
    public func play() {
        // A live source starts from the caller's thread, and through its start
        // gate; a film goes through the feed queue, as it always did.
        if live != nil {
            playLive()
            return
        }
        feedQueue.async { [self] in
            guard input != nil, !stopped else { return }
            // Resuming from `.ended` would need a seek first; a host that wants
            // replay calls seek(to: .zero) then play().
            guard storedStateIsResumable else { return }
            timeline.setRate(1, time: clockAnchored ? timeline.currentTime : anchorTime)
            setState(.playing)
            pump()
        }
    }

    /// Pause playback. Only a pipeline that is `.playing` is paused. A film's
    /// `pause()` goes through the feed queue like its `play()` (behind a `load` that
    /// is still running); a live source's acts at once, on the caller's thread — see
    /// `play()` for what that means before `load` has returned. (Either way a
    /// `pause()` made while loading finds nothing playing and pauses nothing.)
    public func pause() {
        if live != nil {
            pauseLive()
            return
        }
        feedQueue.async { [self] in
            guard input != nil, !stopped, state == .playing else { return }
            timeline.setRate(0, time: timeline.currentTime)
            setState(.paused)
        }
    }

    /// `play()` of a live source. **From the caller's thread**, not through the
    /// feed queue: with a live source the feed queue sits parked inside
    /// `av_read_frame` (the reader blocks until the next packet), and a play
    /// request queued behind it is served only when enough audio has come in to
    /// fill the queues — about half a second in the probe, which is half a second
    /// of black screen between "ready" and the clock. The clock is thread-safe
    /// and the gate has its own lock, so nothing here needs the feed queue; it is
    /// only asked to carry on reading afterwards.
    ///
    /// The gate decides whether the clock starts now (the audio already covers
    /// the first picture, or there is nothing to wait for) or is held (the timer
    /// is then set, and the reader reads on until the audio, the timer or the
    /// cap opens the gate). The state is `.playing` either way: the host asked
    /// for play, and the clock follows within the gate's limit. The state moves
    /// **inside the gate's lock**, in the same breath as the clock: a seek that
    /// ends meanwhile (`finishLiveSeek`) reads it under that lock and so finds the
    /// clock and the state together.
    private func playLive() {
        guard let startGate, storedStateIsResumable else { return }
        var moved = false
        let outcome = startGate.play(
            start: { anchor in
                timeline.setRate(1, time: anchor == nil ? .zero : timeline.currentTime)
            },
            accepted: { moved = moveStateIfResumable(to: .playing) }
        )
        if moved { onStateChange?(.playing) }
        switch outcome {
        case .ignored:
            return
        case .resumed, .stillHolding:
            break
        case .started(let opener):
            emit(.clockStarted(by: opener))
        case .holding(let generation):
            timing.after(live?.gate.maxWaitMilliseconds ?? 0) { [weak self] in
                self?.gateTimerFired(generation: generation)
            }
        }
        feedQueue.async { [self] in pump() }
    }

    /// `pause()` of a live source, from the caller's thread for the reason
    /// `playLive` is — and for the order it keeps: a `pause()` queued on the feed
    /// queue would run *after* a `play()` that came behind it and undo it.
    /// Pausing ends a hold that is on; the gate's lock is what orders the pause
    /// against whatever is about to start the clock, and the state moves inside
    /// it, with the clock (see `playLive`).
    private func pauseLive() {
        guard let startGate, state == .playing else { return }
        var moved = false
        startGate.pause {
            timeline.setRate(0, time: timeline.currentTime)
            moved = moveStateIfResumable(to: .paused)
        }
        if moved { onStateChange?(.paused) }
    }

    /// The gate's timer ran out for the hold of `generation` (any thread).
    private func gateTimerFired(generation: Int) {
        guard let startGate else { return }
        let opener = startGate.timerFired(generation: generation) {
            timeline.setRate(1, time: timeline.currentTime)
        }
        if let opener { emit(.clockStarted(by: opener)) }
    }

    /// Seek to `time`: libavformat lands on the keyframe at or before it, the
    /// decoders are flushed, and frames between the keyframe and the target are
    /// decoded but discarded (up to `Pacing.maxSeekDiscardSeconds` of them), so
    /// the clock re-anchors on the first frame at or after `time`. Beyond that
    /// window — a very long GOP — playback resumes at the keyframe instead,
    /// which is late by less than showing nothing while a whole GOP decodes.
    ///
    /// Seeks coalesce: a scrub that queues several before the first has run
    /// executes only the newest, because each earlier one would flush and
    /// refill a queue the next one flushes again.
    public func seek(to time: CMTime) {
        performSeek(to: time, forceRefill: false)
    }

    /// - Parameter forceRefill: flush and re-prime even when the demuxer
    ///   refuses the seek (renderer recovery needs the flush more than the
    ///   position).
    private func performSeek(to time: CMTime, forceRefill: Bool) {
        let generation = seekLock.withLock {
            seekGeneration += 1
            return seekGeneration
        }
        feedQueue.async { [self] in
            guard let input, !stopped else { return }
            // Superseded before it ran: the newer seek does the work.
            guard isCurrentSeek(generation) else { return }
            let wasPlaying = state == .playing

            // Stop the clock first: refilling under a running clock means every
            // buffer we enqueue lands in the clock's past and is dropped.
            timeline.setRate(0, time: timeline.currentTime)

            guard seekDemuxer(input, to: time) || forceRefill else {
                // A source with no index (raw MPEG-2 TS) can refuse; leaving the
                // demuxer where it is beats tearing the session down.
                if live != nil { finishLiveSeek(resumingAt: { timeline.currentTime }); return }
                setState(wasPlaying ? .playing : .paused)
                if wasPlaying { timeline.setRate(1, time: timeline.currentTime) }
                return
            }
            // `forceRefill` with a refused seek: a renderer recovery on a
            // non-seekable source. The demuxer stays where it is and the
            // renderers are re-fed from there — a gap of the queue's
            // look-ahead, which beats staying black.

            videoDecoder?.flushBuffers()
            audioDecoder?.flushBuffers()
            clearPendingVideo()
            pendingAudio.removeAll()
            // Hold the last frame instead of blanking: the post-seek keyframe can
            // be half a second of decode away on exactly the codecs this path
            // serves, and a black flash reads as a bug.
            videoSink.flush(removingDisplayedImage: false)
            audioSink.flush()
            reachedEOF = false
            videoTailPending = false
            clockAnchored = false
            cancelEndObserver()
            // The renderer's queue is gone with the flush, and any in-flight
            // track-switch discard is moot — the seek moved the target.
            lastEnqueuedVideoPTS = .invalid
            lastEnqueuedVideoEnd = .invalid
            lastEnqueuedAudioEnd = .invalid
            subtitleCues.reset()
            beginDiscarding(upTo: time)

            do {
                try pumpUntilAnchored(bailingIfSuperseded: generation)
            } catch {
                fail(error)
                return
            }
            guard isCurrentSeek(generation) else {
                // A newer seek arrived while this one was decoding towards its
                // target; it is queued right behind us and will flush anyway,
                // so don't restart the clock on a position nobody wants.
                return
            }
            if live != nil {
                finishLiveSeek(resumingAt: { anchorTime })
                pump()
                return
            }
            setState(wasPlaying ? .playing : .paused)
            if wasPlaying {
                timeline.setRate(1, time: anchorTime)
            }
            pump()
        }
    }

    /// The end of a seek of a **live** source — a renderer recovery, or a seek the
    /// source refused — which does not write the state and does not read
    /// `wasPlaying`. A film's `play()` and `pause()` are queued behind a seek on
    /// the feed queue, so what the seek found at its start is still what is true at
    /// its end; a live source's run on the caller's thread and can have come while
    /// the seek was flushing and refilling. Restoring the state from `wasPlaying`
    /// would then overwrite them — a `play()` ends as `.paused` with a clock that
    /// runs (and a later `pause()` is refused for want of a playing state), a
    /// `pause()` as `.playing` with a clock that was started again — so the host's
    /// last word stands, and the seek only gives the clock back what it took: the
    /// gate (`seekEnded`) reads the state under its own lock and starts the clock at
    /// `time` when the state is `.playing` and the clock is not being held for the
    /// sound.
    private func finishLiveSeek(resumingAt time: () -> CMTime) {
        _ = startGate?.seekEnded(
            playing: { state == .playing },
            start: { timeline.setRate(1, time: time()) }
        )
    }

    private func isCurrentSeek(_ generation: UInt64) -> Bool {
        seekLock.withLock { seekGeneration == generation }
    }

    /// Position the demuxer at the keyframe at or before `time`. Stream index
    /// -1 + `AV_TIME_BASE` units lets libavformat pick its reference stream
    /// instead of us rescaling onto a guess; `avformat_seek_file` rather than
    /// `av_seek_frame` because the latter trips assertions in matroskadec with
    /// nested elements (AGENTS.md). Returns false when the source refused (no
    /// index — raw MPEG-2 TS), in which case the position is unchanged.
    ///
    /// Bounded by the read guard: a Matroska without Cues turns a timestamp
    /// seek into a linear scan of the whole container (66 s on one 5.4 GB
    /// file, AGENTS.md), and over a starving server that scan never ends. On
    /// expiry the seek fails like a refused one, and the latched
    /// `AVERROR_EXIT` is cleared so the context can read again.
    private func seekDemuxer(_ input: UnsafeMutablePointer<AVFormatContext>, to time: CMTime) -> Bool {
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite, seconds < Double(Int64.max) / Double(AV_TIME_BASE) else { return false }
        let target = Int64(max(0, seconds) * Double(AV_TIME_BASE))
        let readGuard = stateLock.withLock { interruptGuard }
        readGuard?.arm(budget: Self.seekBudget)
        let result = demuxSeek(input, target)
        // Cancellation is permanent: disarming a seek must not undo a stop
        // that arrived while FFmpeg was blocked inside it.
        readGuard?.disarm()
        if let pb = input.pointee.pb, pb.pointee.error < 0 {
            pb.pointee.error = 0
        }
        guard result >= 0 else { return false }
        avformat_flush(input)
        return true
    }

    /// Generous like the probe's: a healthy index seek is milliseconds, so
    /// the budget only ever cuts off a scan that was not going to finish.
    static let seekBudget: Duration = SourceOpenTuning.probeBudget

    /// Arm the decode-and-discard window after a seek: the keyframe libavformat
    /// landed on is *before* the target, and everything between is decoded
    /// (the decoder needs it as reference) but not shown. Video strictly
    /// before the target goes, audio that ENDS at or before it goes, and the
    /// clock anchors on the first survivor — so playback resumes where the
    /// user asked, not where the GOP happened to start. `seekDiscardOrigin`
    /// bounds the window (see `acceptVideo`).
    private func beginDiscarding(upTo target: CMTime) {
        // `<` semantics on a `<=` comparison: one microsecond back, so the frame
        // exactly at the target survives.
        discardVideoUpTo = target - CMTime(value: 1, timescale: 1_000_000)
        discardAudioBefore = target
        seekDiscardOrigin = nil
        discardIsBounded = true
    }

    /// Read and decode until the clock is anchored on a first frame and one
    /// drain pass has offered it to the sink — the minimum `load` must do
    /// before it can return. Bounded by EOF and by the pending caps, the same
    /// way `pump` is.
    private func pumpUntilAnchored(bailingIfSuperseded generation: UInt64? = nil) throws {
        while !stopped, !reachedEOF || videoTailPending {
            if let generation, !isCurrentSeek(generation) { return }
            if clockAnchored {
                drainPending()
                return
            }
            let videoCapped = heldVideoBytes >= pacing.maxPendingVideoBytes
                || pendingVideo.count >= videoDepthSetting * pacing.hardCapMultiplier
            let audioCapped = pendingAudio.count >= pacing.audioDepth * pacing.hardCapMultiplier
            if videoCapped || audioCapped { return }
            if reachedEOF, let videoDecoder {
                videoTailPending = try videoDecoder.receiveOneAtEOF(emit: acceptVideo)
            } else {
                try readAndDecodeOnePacket()
            }
        }
        drainPending()
    }

    /// Re-read the source from where the listener is and refill the audio
    /// renderer from there, leaving the clock and the picture alone. What a
    /// track switch and an offset change both need, and the only part of
    /// either that is delicate. Feed queue only.
    ///
    /// - Parameter install: the change itself, applied between the rewind and
    ///   the flush — a new decoder, or nothing. Runs on the feed queue.
    private func refeedAudioFromPlayhead(
        _ input: UnsafeMutablePointer<AVFormatContext>, installing install: () -> Void
    ) {
        // Rewind the demuxer to the clock's present so the audio picks up
        // where the listener is, not where the read cursor had run ahead to.
        // `.invalid` clock (never anchored) means nothing has played yet —
        // the read position IS the present, skip the seek.
        let now = timeline.currentTime
        // Positive output delay means the source audio we need is earlier
        // than the playhead; negative delay needs later source samples.
        let audioTarget = now - CMTime(seconds: audioDelaySeconds, preferredTimescale: 1_000_000)
        let rewound = now.isNumeric && seekDemuxer(input, to: min(now, audioTarget))

        install()
        pendingAudio.removeAll()
        audioSink.flush()
        cancelEndObserver()
        discardAudioBefore = audioTarget

        if rewound {
            // A refused rewind at EOF cannot enqueue a new audio boundary;
            // keep the old horizon so audio-only playback does not end now.
            lastEnqueuedAudioEnd = .invalid
            // The rewind re-reads video the renderer already holds: flush
            // the decoder (its reference chain broke with the seek) and
            // drop re-decoded frames up to the renderer's horizon, so the
            // video path never notices anything happened.
            videoDecoder?.flushBuffers()
            clearPendingVideo()
            discardVideoUpTo = lastEnqueuedVideoPTS
            discardIsBounded = false
            // The rewind lands on a keyframe before the present; audio
            // from that gap is late (playing) or a stale burst on resume
            // (paused) — drop it here rather than trusting the renderer.
            reachedEOF = false
            videoTailPending = false
        }
    }

    /// Change the audio offset while the title is playing — lip-sync
    /// correction is something a viewer turns with the picture in front of
    /// them, not a value chosen before the first frame.
    ///
    /// Clamped to +/-2 s; a non-finite value becomes zero. Video, subtitles
    /// and the clock are untouched, and the rate never changes.
    ///
    /// **When it takes effect.** On this path, at once: the offset is applied
    /// where a decoded buffer is handed to the renderer, so nothing on disk
    /// or in a container constrains it. What the renderer already holds was
    /// shifted by the OLD value, so the call flushes it and refills from the
    /// source at the playhead — the same move a track switch makes. The
    /// audible cost is a gap of decode-to-playhead time, not a re-buffer;
    /// `audioDelaySeconds` reports the new value as soon as the call has run,
    /// and it is then true of everything the renderer holds.
    ///
    /// Works while paused (the new offset is primed at the paused position)
    /// and refuses only what a track switch refuses: a pipeline that is not
    /// in a playable state.
    ///
    /// - Parameter completion: called on the feed queue with whether the
    ///   offset changed. Optional — a slider can fire and forget and read
    ///   `audioDelaySeconds` for the settled answer.
    public func setAudioDelaySeconds(
        _ seconds: Double, completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        let value = AudioDelay.normalized(seconds)
        feedQueue.async { [self] in
            guard let input, !stopped, storedStateIsResumable else {
                completion?(false)
                return
            }
            guard value != audioDelaySeconds else {
                // No flush for a change that changes nothing: a slider that
                // settles back on its old value must not cost a gap.
                completion?(true)
                return
            }
            stateLock.withLock { storedAudioDelaySeconds = value }
            if audioDecoder != nil {
                refeedAudioFromPlayhead(input) {
                    // The demuxer moved; the decoder's frames belong to the
                    // old read position.
                    audioDecoder?.flushBuffers()
                }
            }
            pump()
            completion?(state != .failed)
        }
    }

    /// Switch the audio to another of the source's tracks, mid-playback,
    /// without touching the clock or the video renderer (issue #35).
    ///
    /// `streamIndex` is the source stream index, i.e.
    /// `AudioTrackInfo.streamIndex` from `selectableAudioTracks`. Selecting the
    /// already-playing track is a no-op that still reports success. The switch
    /// is refused (`completion(false)`) when the pipeline isn't in a playable
    /// state, the index isn't a selectable audio stream, or the new track's
    /// decoder fails to open — in every refusal the current track keeps
    /// playing, because the old decoder is only torn down *after* the new one
    /// stands.
    ///
    /// The audible gap depends on transport and decode-to-playhead time. The
    /// clock continues running and the video renderer keeps its queued frames.
    /// Works identically while paused — the new
    /// track is primed at the paused position and plays on `play()`.
    ///
    /// - Parameter completion: called on the feed queue with whether the
    ///   switch happened. Optional — fire-and-forget is fine for a menu tap;
    ///   read `selectedAudioStreamIndex` for the settled answer.
    public func selectAudioTrack(
        streamIndex: Int,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        feedQueue.async { [self] in
            guard let input, !stopped, storedStateIsResumable else {
                completion?(false)
                return
            }
            if audioStreamIndex >= 0, streamIndex == Int(audioStreamIndex) {
                completion?(true)
                return
            }
            guard streamIndex >= 0, streamIndex < Int(input.pointee.nb_streams),
                  let stream = input.pointee.streams[streamIndex],
                  stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
            else {
                completion?(false)
                return
            }

            // New decoder first: a track whose decoder can't open must leave
            // the current track playing, not playback silent.
            let newDecoder: SoftwareAudioDecoder
            do {
                newDecoder = try SoftwareAudioDecoder(
                    codecpar: stream.pointee.codecpar,
                    timeBase: stream.pointee.time_base
                )
            } catch {
                completion?(false)
                return
            }

            // Rewind the demuxer to the clock's present so the new track picks
            // up where the listener is, not where the read cursor had run
            // ahead to. `.invalid` clock (never anchored) means nothing has
            // played yet — the read position IS the present, skip the seek.
            let hadAudio = audioDecoder != nil
            refeedAudioFromPlayhead(input) {
                audioDecoder?.close()
                audioDecoder = newDecoder
                audioStreamIndex = Int32(streamIndex)
                stateLock.withLock { storedSelectedAudioStreamIndex = Int32(streamIndex) }
            }

            if !hadAudio {
                // The source loaded without a working audio decoder (the best
                // stream's codec is missing from this build) — the sink was
                // never attached, so the switch is also the audio bring-up.
                timeline.attach(audioSink)
                audioSink.requestSamples(on: feedQueue) { [weak self] in
                    self?.pump()
                }
            }

            pump()
            completion?(state != .failed)
        }
    }

    /// Tear everything down. The pipeline is single-use afterwards.
    public func stop() {
        // A live clock must not start any more, from anywhere: before everything
        // else, so a `play()` or the gate's timer that comes after this finds the
        // gate off, and the rate the feed queue sets below is the last word.
        startGate?.deactivate()
        // Trip the read guard BEFORE queueing behind the feed loop: the loop
        // may be blocked inside `av_read_frame` against a server that stopped
        // answering, and `feedQueue.sync` would wait on exactly that read.
        // With the guard tripped the read aborts (`AVERROR_EXIT`), the loop
        // fails out, and the sync below gets its turn. Permanent cancellation
        // survives a concurrently finishing seek disarming its deadline.
        stateLock.withLock { interruptGuard }?.cancel()
        feedQueue.sync {
            guard !stopped else { return }
            stopped = true
            timeline.setRate(0, time: timeline.currentTime)
            videoSink.stopRequestingSamples()
            audioSink.stopRequestingSamples()
            videoSink.stopObservingFailure()
            audioSink.stopObservingFailure()
            videoSink.flush(removingDisplayedImage: true)
            audioSink.flush()
            teardown()
            setState(.idle)
        }
    }

    /// What a live join did not feed to a decoder, so far: video packets before
    /// the first keyframe, and audio packets the decoder rejected as invalid
    /// while the stream was being joined (`LiveTuning.skipUndecodableBeforeFirstKeyframe`).
    /// Always `(0, 0)` for a film.
    var skippedPackets: (video: Int, audio: Int) {
        stateLock.withLock { (storedSkippedVideoPackets, storedDroppedAudioPackets) }
    }

    /// Of `skippedPackets.video`, the keyframes the join passed over because they
    /// carried no parameter sets (`joinNeedsParameterSets`). Always 0 for a film, and
    /// for a stream whose probe found its parameter sets.
    var skippedForParameterSets: Int {
        stateLock.withLock { storedSkippedForParameterSets }
    }

    /// The analysis caps the loaded format context holds, read back from
    /// libavformat: what an open's options *asked for* (`SourceOpenTuning`) and
    /// what the context ended up with are two claims, and a test needs the second.
    /// `nil` before a load. For tests.
    var openCaps: (probeSizeBytes: Int64, analyzeDurationMicroseconds: Int64, fpsProbeSize: Int32)? {
        feedQueue.sync {
            guard let input else { return nil }
            return (input.pointee.probesize, input.pointee.max_analyze_duration, input.pointee.fps_probe_size)
        }
    }

    /// Block until the feed queue has run everything already scheduled on it.
    /// Exists for tests, whose assertions would otherwise race the async
    /// transport calls; harmless in production and never called there.
    func waitForFeedQueue() {
        feedQueue.sync { }
    }

    /// Park the feed queue until `gate` is signalled. Exists so a test can
    /// queue several transport calls and know they are pending *together* —
    /// the precondition seek coalescing is about. Never called in production.
    func blockFeedQueueForTesting(until gate: DispatchSemaphore) {
        feedQueue.async { gate.wait() }
    }

    /// Decoded pictures waiting for the display layer, counted on the feed
    /// queue (the number `pendingVideoBytes` is the bytes of). For tests.
    var pendingVideoFramesForTesting: Int {
        feedQueue.sync { pendingVideo.count }
    }

    /// Hand `packet` to the video decoder on the feed queue, the way the feed loop
    /// does, and wait for it: a packet of the test's choosing, such as one a
    /// hardware decoder refuses, so that what the decoder tells its owner on the
    /// way (`LiveEvent.decoderFellBackToCPU`) can be seen coming out of the real
    /// wiring. `false` when there is no video decoder. For tests.
    func decodeVideoPacketForTesting(_ packet: UnsafeMutablePointer<AVPacket>) throws -> Bool {
        try feedQueue.sync {
            guard videoDecoder != nil else { return false }
            try decodeVideoPacket(packet)
            return true
        }
    }

    /// The video decoder asks for a rejoin after the next packet it is handed, as it does
    /// after a hardware failure (`SoftwareVideoDecoder.requestRejoinForTesting`). On the feed
    /// queue. `false` when there is no video decoder. For tests.
    func requestVideoRejoinForTesting() -> Bool {
        feedQueue.sync {
            guard let videoDecoder else { return false }
            videoDecoder.requestRejoinForTesting()
            return true
        }
    }

    /// Whether the video join is (again) looking for its start: no packet has been
    /// handed to the decoder since the join began or since it was begun anew after a
    /// hardware failure (`rejoinVideo`). For tests.
    var joiningVideoForTesting: Bool {
        feedQueue.sync { joiningVideo }
    }

    /// The live start gate, `nil` for a film. For tests.
    var startGateForTesting: LiveStartGate? { startGate }

    /// Whether this pipeline has any live machinery at all — a start gate, a
    /// picture gauge — and how many times it has taken a lock of its own: a
    /// film has none and takes none, which is what a test of the film path asks.
    var liveMachineryForTesting: (exists: Bool, lockAcquisitions: Int) {
        (startGate != nil || heldPictures != nil || counterGauge != nil,
         (startGate?.acquisitions ?? 0) + (heldPictures?.acquisitions ?? 0) + (counterGauge?.acquisitions ?? 0))
    }

    /// The compressed picture packets set aside right now, counted on the feed
    /// queue: how many, how many bytes, and the stream time they span in seconds.
    /// Always `(0, 0, 0)` for a film. For tests.
    var deferredVideoForTesting: (count: Int, bytes: Int, spanSeconds: Double) {
        feedQueue.sync { (deferredVideo.count, deferredVideo.bytes, deferredVideo.spanSeconds) }
    }

    /// Say that the system reports memory pressure (or no longer does), the way the
    /// memory-pressure source does on the feed queue - without the pool flush, and
    /// without a pump pass; the next renderer request makes one. For tests.
    func setMemoryPressureForTesting(_ pressure: Bool) {
        feedQueue.sync { underMemoryPressure = pressure }
    }

    // MARK: - Setup

    /// Same open pattern as `HLSRemuxer` / `SourceProbe`: the caller's headers
    /// ride the demux connection, dropped HTTP connections reconnect, and the
    /// analysis runs under the shared read caps (`SourceOpenTuning`) — over a
    /// network this open IS the wait the user sees.
    private func openInput(url: URL, httpHeaders: [String: String], coordinatedHTTP: Bool = false) throws {
        var openOptions = SourceOpenTuning.makeOptions(httpHeaders: httpHeaders, live: live)
        defer { av_dict_free(&openOptions) }

        // The guard has to exist before the open — the blocking reads check
        // the URLContext's copy of the callback, taken at creation — and it
        // is armed across open + analysis so a starving server produces an
        // error instead of a caller parked forever (`stop()` trips it too).
        let readGuard = ReadInterruptGuard()
        stateLock.withLock { interruptGuard = readGuard }
        var context = readGuard.makeContext()
        if coordinatedHTTP, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let context {
            do { try readGuard.installHTTPInput(on: context, url: url, headers: httpHeaders) }
            catch { avformat_free_context(context); throw error }
        }
        readGuard.arm(budget: SourceOpenTuning.probeBudget)
        defer { readGuard.disarm() }

        let sourceSpec = url.isFileURL ? url.path : url.absoluteString
        try FFmpegError.check(
            avformat_open_input(&context, sourceSpec, nil, &openOptions),
            "avformat_open_input"
        )
        input = context
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        // `find_stream_info` swallows aborted reads — cut off mid-analysis it
        // returns success with half-filled parameters. The clock is the honest
        // witness (see `SourceProbe.open`).
        if readGuard.shouldInterrupt {
            throw FFmpegError(code: swift_AVERROR_EXIT(), operation: "open budget exhausted")
        }
        try describeInput()
    }

    /// Take over a probe's context: its guard, its description, and a read
    /// position the probe left wherever its reads ended (the interlace
    /// verification decodes a dozen frames). Playback starts at the head, so
    /// rewind and flush before the first packet is read.
    private func adoptInput(
        _ context: UnsafeMutablePointer<AVFormatContext>, from probed: ProbedSource
    ) throws {
        input = context
        adoptedSource = probed
        stateLock.withLock { interruptGuard = probed.interruptGuard }
        // An expired probe budget latched AVERROR_EXIT in the AVIOContext and
        // the first read here would return it verbatim; the probe clears it,
        // but a context that travelled through other hands may not have been.
        if let pb = context.pointee.pb, pb.pointee.error < 0 {
            pb.pointee.error = 0
        }
        // A LIVE input that cannot seek is adopted where the probe left it: it has
        // no head to go back to (its head is wherever the join happened), and
        // `avformat_find_stream_info` left the packets it read buffered in this
        // context, so the read simply goes on from them. The rewind is not even
        // tried: `av_seek_frame` flushes those buffered packets first, and then
        // either fails (a pipe) or goes back the only way an input that cannot
        // seek can — FFmpeg's http asks the origin for the stream again, from its
        // start. And the source is not opened a second time either (the fresh
        // open below): for a channel either is a second subscription to the
        // tuner, which the relay in front of it refuses. Only when the host says
        // the source is live (`live`) AND the input reports it cannot seek: a
        // film on a range-less server keeps the rewind and the fresh open below,
        // since starting at the head of the film is the point.
        //
        // What is no longer buffered: the interlace check of a declared-interlaced
        // H.264 video reads up to 120 packets out of this input before we get it
        // (`SourceProbe.open`), so on such a channel the start can be up to one GOP
        // later than with a rewind. Progressive and MPEG-2 channels are not
        // affected.
        if live != nil, let pb = context.pointee.pb, pb.pointee.seekable == 0 {
            try describeInput(using: probed.info)
            return
        }
        guard seekDemuxer(context, to: .zero) else {
            // A source that cannot rewind (a range-less HTTP server, a pipe)
            // would start wherever the probe's interlace verification left
            // it — the first frames of the film silently clipped. A fresh
            // open costs the round trip this path was meant to save, and is
            // the only way to start at the head there.
            teardownInput()
            try openInput(url: probed.url, httpHeaders: probed.httpHeaders,
                          coordinatedHTTP: probed.interruptGuard.usesCoordinatedHTTP)
            return
        }
        try describeInput(using: probed.info)
    }

    /// Close the demux context (and release what travels with it) without
    /// touching decoders or sinks — the adopt-then-reopen fallback.
    private func teardownInput() {
        if input != nil {
            let readGuard = stateLock.withLock { interruptGuard }
            withExtendedLifetime(readGuard) {
                avformat_close_input(&input)
            }
        }
        adoptedSource = nil
        stateLock.withLock { interruptGuard = nil }
    }

    /// Publish duration and the per-stream description off the open context,
    /// and allocate the read packet. `info` lets an adopted context reuse the
    /// probe's answer — which includes the verified interlace verdict that
    /// costs decoded frames and must not be paid twice.
    private func describeInput(using info: SourceInfo? = nil) throws {
        guard let context = input else { throw Failure.notLoaded }
        let known = context.pointee.duration
        if known != swift_AV_NOPTS_VALUE() {
            stateLock.withLock { storedDurationSeconds = Double(known) / Double(AV_TIME_BASE) }
        }

        // The probe's per-stream description, off this very context — track
        // menus and chapter markers for the host, plus the enumeration half of
        // audio selection. No interlace verification on a self-opened context:
        // that read consumes packets, and this context's read position is the
        // playback.
        let description = info ?? SourceProbe.describe(input: context)
        let selectable = description.audioTracks.filter { track in
            guard track.streamIndex < Int(context.pointee.nb_streams),
                  let stream = context.pointee.streams[track.streamIndex]
            else { return false }
            return avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id) != nil
        }
        stateLock.withLock {
            storedSourceInfo = description
            storedSelectableAudioTracks = selectable
        }

        guard let allocated = av_packet_alloc() else {
            throw FFmpegError(code: -1, operation: "av_packet_alloc")
        }
        packet = allocated
    }

    /// What a live source's video decoder tells the pipeline, as closures, which turn
    /// into the host's events (`LiveEvent`). Only a live source has them: a film's
    /// decoder is told to say nothing, so a film has no closure and no event. Each
    /// holds the pipeline **weakly**: the decoder is the pipeline's, and a closure
    /// must not make the pipeline its own owner.
    struct LiveDecoderCallbacks {
        /// VideoToolbox was given up on and the stream goes on in software.
        let fellBackToCPU: @Sendable (Int32) -> Void
        /// VideoToolbox failed on the first picture and was opened once more.
        let retriedHardware: @Sendable (Int32) -> Void
        /// Whether that retry still fits the host's start budget: it costs the time to the
        /// next keyframe, so it is made only if it ends before the deadline with room to spare.
        let mayRetryHardware: @Sendable () -> Bool
        /// The decoder was opened with VideoToolbox and the first picture came in software
        /// (the argument is the pixel format's name).
        let refusedHardware: @Sendable (String) -> Void
    }

    private func makeLiveDecoderCallbacks() -> LiveDecoderCallbacks? {
        guard live != nil else { return nil }
        return LiveDecoderCallbacks(
            fellBackToCPU: { [weak self] code in self?.emit(.decoderFellBackToCPU(code: code)) },
            retriedHardware: { [weak self] code in self?.emit(.hardwareRetried(code: code)) },
            mayRetryHardware: { [weak self] in
                guard let self else { return false }
                return LiveStartBudget.allowsHardwareRetry(at: self.timing.now(), deadline: self.startDeadline)
            },
            refusedHardware: { [weak self] format in self?.emit(.hardwareRefused(pixelFormat: format)) }
        )
    }

    /// The closures a video decoder of this pipeline is given - the pipeline's side of
    /// what the decoder reports - so that a test can call them without a hardware decode
    /// that fails or refuses on cue. `nil` for a film. For tests.
    var liveDecoderCallbacksForTesting: LiveDecoderCallbacks? { makeLiveDecoderCallbacks() }

    private func makeDecoders(audioStreamIndex requestedAudioStream: Int?) throws {
        guard let input else { throw Failure.notLoaded }

        let video = av_find_best_stream(input, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        if video >= 0, let stream = input.pointee.streams[Int(video)] {
            do {
                let callbacks = makeLiveDecoderCallbacks()
                // Declared interlaced → run the deinterlacer. Routing only
                // sends *verified* interlaced sources here, so this mostly
                // agrees with the probe; when a host loads the pipeline
                // directly, `bwdif deint=interlaced` still passes progressive
                // frames through untouched, so over-engaging costs the
                // hardware route, never correctness.
                let fieldOrder = stream.pointee.codecpar.pointee.field_order
                let declaredInterlaced = fieldOrder == AV_FIELD_TT
                    || fieldOrder == AV_FIELD_BB
                    || fieldOrder == AV_FIELD_TB
                    || fieldOrder == AV_FIELD_BT
                videoDecoder = try SoftwareVideoDecoder(
                    codecpar: stream.pointee.codecpar,
                    timeBase: stream.pointee.time_base,
                    averageFrameRate: stream.pointee.avg_frame_rate,
                    sampleAspectRatio: stream.pointee.sample_aspect_ratio,
                    allowHardware: allowHardwareDecode,
                    deinterlace: declaredInterlaced,
                    live: live,
                    onHardwareFallback: callbacks?.fellBackToCPU,
                    onHardwareRetry: callbacks?.retriedHardware,
                    mayRetryHardware: callbacks?.mayRetryHardware,
                    onHardwareRefused: callbacks?.refusedHardware
                )
                videoStreamIndex = video
                videoScanCodec = Self.scanCodec(for: stream.pointee.codecpar.pointee.codec_id)
                timeline.attach(videoSink)
            } catch {
                // No decoder for this video codec in this build. Audio-only
                // playback of a video file is a poor experience but a better one
                // than a failed load, and `SoftwareDecoderAvailability` is how a
                // router avoids getting here in the first place.
                videoDecoder = nil
                videoStreamIndex = -1
            }
        }

        // A live H.264 stream whose extradata carries its SPS is routed by it now, before any
        // packet: the decoder that is about to be fed is the one the stream needs.
        if live != nil, videoDecoder != nil, let stream = input.pointee.streams[Int(videoStreamIndex)] {
            try routeByExtradata(of: stream)
        }

        var audio = av_find_best_stream(input, AVMEDIA_TYPE_AUDIO, -1, video, nil, 0)
        if let pick = requestedAudioStream, pick >= 0, pick < Int(input.pointee.nb_streams),
           let picked = input.pointee.streams[pick],
           picked.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
            // The host's choice beats "best stream", which varies with what the
            // analysis happened to read. A pick that is not an audio stream of
            // this source falls through to the best one, as before.
            audio = Int32(pick)
        }
        if audio >= 0, let stream = input.pointee.streams[Int(audio)] {
            do {
                audioDecoder = try SoftwareAudioDecoder(
                    codecpar: stream.pointee.codecpar,
                    timeBase: stream.pointee.time_base
                )
                audioStreamIndex = audio
                stateLock.withLock { storedSelectedAudioStreamIndex = audio }
                timeline.attach(audioSink)
            } catch {
                audioDecoder = nil
                audioStreamIndex = -1
            }
        }

        guard videoDecoder != nil || audioDecoder != nil else {
            throw Failure.noDecodableStream
        }

        // Only a live source is being joined; a film starts where it starts and
        // every error is an error from the first packet on.
        if live?.skipUndecodableBeforeFirstKeyframe == true {
            joiningVideo = videoDecoder != nil
            joiningAudio = audioDecoder != nil
            // A stream the probe left without its parameter sets cannot be joined at
            // just any keyframe (`joinNeedsParameterSets`). The stream's own
            // `extradata_size` is the probe's answer; the tuning's wait is the switch.
            if joiningVideo, let live, live.parameterSetWaitMilliseconds > 0,
               let stream = input.pointee.streams[Int(videoStreamIndex)] {
                let parameters = stream.pointee.codecpar.pointee
                joinNeedsParameterSets = Self.joinNeedsParameterSets(
                    codec: parameters.codec_id, extradataSize: Int(parameters.extradata_size)
                )
            }
        }
        // A live clock waits for the audio to meet the picture, which a source
        // with one of the two has nothing to wait for.
        startGate?.configure(video: videoDecoder != nil, audio: audioDecoder != nil)
    }

    /// Both renderers pull on the same serial queue, so a callback can never run
    /// concurrently with the feed loop — it just re-enters it.
    private func startRequestingSamples() {
        if videoDecoder != nil {
            videoSink.requestSamples(on: feedQueue) { [weak self] in
                self?.pump()
            }
        }
        if audioDecoder != nil {
            audioSink.requestSamples(on: feedQueue) { [weak self] in
                self?.pump()
            }
        }
    }

    // MARK: - The feed loop

    /// One pass of drain-then-read. Always on `feedQueue`.
    private func pump() {
        guard !stopped, input != nil else { return }
        do {
            while !stopped {
                drainPending()

                // Live only — a film is never holding, and asks nothing to know
                // it: no lock, no gate.
                let holding = isHoldingTheClock()
                clockIsHeld = holding
                // Live only: the picture packets that were set aside while the decoded
                // queue was full are decoded first, in order, as far as it has room now -
                // before anything is read, so before any picture packet read later.
                try decodeDeferredVideo()

                let videoDepth = underMemoryPressure ? min(2, videoDepthSetting) : videoDepthSetting
                let audioDepth = underMemoryPressure ? min(8, pacing.audioDepth) : pacing.audioDepth
                let videoWantsMore = videoDecoder != nil && pendingVideo.count < videoDepth
                let audioWantsMore = audioDecoder != nil && pendingAudio.count < audioDepth
                guard videoWantsMore || audioWantsMore || reachedEOF || holding else {
                    noteReaderHeld(byVideoCap: false, byDeferredLimit: false)
                    pauseFeedLoop()
                    return
                }

                // The bound on "read for whoever is still hungry": one stream's
                // queue may run ahead of its depth while we chase the other, but
                // not without limit — and for video the limit is BYTES, because
                // a frame count says nothing about what 4K costs.
                let videoCapped = isVideoQueueCapped()
                let audioCapped = pendingAudio.count >= audioDepth * pacing.hardCapMultiplier

                if reachedEOF {
                    noteReaderHeld(byVideoCap: false, byDeferredLimit: false)
                    // Live only: what is still set aside is decoded, in order, before the
                    // decoder is asked for its tail - the tail ends the stream.
                    if !deferredVideo.isEmpty { return }
                    if videoTailPending, !videoCapped, let videoDecoder {
                        videoTailPending = try videoDecoder.receiveOneAtEOF(emit: acceptVideo)
                        continue
                    }
                    if !videoTailPending, pendingVideo.isEmpty, pendingAudio.isEmpty {
                        scheduleEndedIfNeeded()
                    }
                    return
                }
                // The caps are for a clock that runs. While it is held the reader
                // goes on past them — the audio is behind the picture in the
                // stream, and a reader that stops here never sees it — and the
                // gate's own cap (`isHoldingTheClock`) is the bound. All of them:
                // the ones shrunk under memory pressure (`underMemoryPressure`:
                // a quarter of the byte cap, a depth of 2) are lifted too, and the
                // gate's cap does not shrink under pressure — that is for the
                // host's memory guard (`pendingVideoBytes`) to catch. The pending
                // audio has no count limit while the hold lasts: its bound is the
                // hold's length (`LiveStartGate`).
                //
                // Live only, the same for a clock that runs: a full picture queue does not
                // stop the reader while the sound still wants more and the picture packets
                // it reads meanwhile have somewhere to wait compressed
                // (`readerMayPassTheVideoCap`); only when they have not does it stop here.
                if (videoCapped || audioCapped) && !holding {
                    if !readerMayPassTheVideoCap(videoCapped: videoCapped, audioWantsMore: audioWantsMore) {
                        let heldByCap = live != nil && videoCapped && audioWantsMore
                        noteReaderHeld(byVideoCap: heldByCap, byDeferredLimit: heldByCap && deferredVideo.isOn)
                        pauseFeedLoop()
                        return
                    }
                }
                noteReaderHeld(byVideoCap: false, byDeferredLimit: false)

                try readAndDecodeOnePacket()
            }
        } catch {
            fail(error)
        }
    }

    /// Hand each sink as much as it will take. Per-sink, so a full video
    /// renderer never blocks the audio renderer.
    private func drainPending() {
        while let next = pendingVideo.first, videoSink.isReadyForMoreSamples {
            videoSink.enqueue(next)
            pendingVideo.removeFirst()
            heldVideoBytes = max(0, heldVideoBytes - Self.decodedByteCount(of: next))
            let pts = CMSampleBufferGetPresentationTimeStamp(next)
            if pts.isValid, !lastEnqueuedVideoPTS.isValid || pts > lastEnqueuedVideoPTS {
                lastEnqueuedVideoPTS = pts
            }
            let end = Self.presentationEnd(of: next)
            if end.isValid, !lastEnqueuedVideoEnd.isValid || end > lastEnqueuedVideoEnd {
                lastEnqueuedVideoEnd = end
            }
            if live != nil { noteVideoLeftTheQueue() }
        }
        while let next = pendingAudio.first, audioSink.isReadyForMoreSamples {
            let delivered: CMSampleBuffer
            do { delivered = try AudioDelay.shifted(next, seconds: audioDelaySeconds) }
            catch { fail(error); return }
            audioSink.enqueue(delivered)
            pendingAudio.removeFirst()
            let end = Self.presentationEnd(of: delivered)
            // Before the horizon below moves: the counters measure against the previous one.
            if live != nil { noteAudioEnqueued(delivered, end: end) }
            if end.isValid, !lastEnqueuedAudioEnd.isValid || end > lastEnqueuedAudioEnd {
                lastEnqueuedAudioEnd = end
            }
            if live != nil { noteAudioDelivered(end: end) }
        }
    }

    private func appendPendingVideo(_ sampleBuffer: CMSampleBuffer) {
        pendingVideo.append(sampleBuffer)
        let bytes = Self.decodedByteCount(of: sampleBuffer)
        heldVideoBytes += bytes
        if live != nil {
            lastVideoFrameBytes = bytes
            publishHeldPictures()
        }
    }

    private func clearPendingVideo() {
        pendingVideo.removeAll()
        heldVideoBytes = 0
        if live != nil {
            publishHeldPictures()
            // Every place that drops the decoded pictures does it because the position
            // they belong to is gone - a flush, a seek, a rewind for a track switch, the
            // teardown - and the pictures set aside belong to the same position: they
            // are freed with them, never decoded after it. The reader starts afresh,
            // too: an episode of it standing still ends here.
            releaseDeferredVideo()
            noteReaderHeld(byVideoCap: false, byDeferredLimit: false)
        }
    }

    // MARK: - The live start (feed queue)

    /// Live only: whether the clock is held for the audio and the reader should
    /// go on reading, with the gate's cap as the bound — decoded pictures held
    /// reach `holdFrames` or `holdBytes` and the clock starts here and now, the
    /// first audio buffers late (the sound sets in a moment later), instead of the
    /// reader standing still and never seeing the audio. `false` for a film
    /// before it has looked at anything.
    ///
    /// **The picture packets set aside count as room** (`DeferredVideoQueue`): while the
    /// decoded pictures are at the gate's cap, the pictures read next wait compressed
    /// instead of being decoded (`deferVideoPacketIfNeeded`), so the reader can still
    /// reach the audio, which a 1080 picture at 50 a second - 128 MiB are 0.86 s of it -
    /// would otherwise never let it do before `holdCap` starts the clock without it. The
    /// hold is still bounded: by the set-aside queue's own bounds, and before them by the
    /// gate's timer (`LiveTuning.Gate.maxWaitMilliseconds`). The gate itself is not changed.
    private func isHoldingTheClock() -> Bool {
        guard let live, let startGate else { return false }
        let decodedRoom = pendingVideo.count < live.gate.holdFrames && heldVideoBytes < live.gate.holdBytes
        let room = decodedRoom || deferredVideo.hasRoom
        switch startGate.hold(roomLeft: room, start: { timeline.setRate(1, time: timeline.currentTime) }) {
        case .notHolding:
            return false
        case .holding:
            return true
        case .opened(let opener):
            emit(.clockStarted(by: opener))
            return false
        }
    }

    // MARK: - Picture packets set aside (live only, feed queue)

    /// Whether the decoded pictures are at the cap the reader stops at: the byte cap
    /// (a quarter of it under memory pressure) or four times the video depth in
    /// pictures. The expression `pump()` always had, a function because the set-aside
    /// pictures ask it too.
    private func isVideoQueueCapped() -> Bool {
        let videoDepth = underMemoryPressure ? min(2, videoDepthSetting) : videoDepthSetting
        let videoByteCap = underMemoryPressure
            ? pacing.maxPendingVideoBytes / 4
            : pacing.maxPendingVideoBytes
        return heldVideoBytes >= videoByteCap
            || pendingVideo.count >= videoDepth * pacing.hardCapMultiplier
    }

    /// Live only: whether the decoded pictures are as many as they may be **right now**,
    /// so that the next picture packet waits compressed instead of being decoded. While
    /// the clock is held (`held`) that is the start gate's cap (`holdFrames`, `holdBytes`:
    /// the caps of `isVideoQueueCapped` are lifted for the hold, and under memory pressure
    /// too, as they always were); otherwise it is the pump's own.
    private func decodedQueueIsFull(clockIsHeld held: Bool) -> Bool {
        if held, let live {
            return pendingVideo.count >= live.gate.holdFrames || heldVideoBytes >= live.gate.holdBytes
        }
        return isVideoQueueCapped()
    }

    /// Live only: whether the reader may read on although the decoded pictures are at
    /// their cap - the sound still wants more, and the picture packets it reads on the
    /// way have somewhere to wait compressed (`DeferredVideoQueue.hasRoom`). Asked
    /// before a read. A film's reader has never been allowed.
    private func readerMayPassTheVideoCap(videoCapped: Bool, audioWantsMore: Bool) -> Bool {
        live != nil && videoCapped && audioWantsMore && deferredVideo.hasRoom
    }

    /// Live only, the hook of `readAndDecodeOnePacket`: a picture packet that has been
    /// read and has passed the join is **set aside instead of decoded** when
    /// - the decoded pictures are full (`decodedQueueIsFull`), or
    /// - pictures are already set aside - **the order is strict**: a packet read later is
    ///   never decoded ahead of one that was read earlier, so it goes behind them
    ///   whatever the decoded queue says.
    ///
    /// It is **never dropped**: whether the queue has room was asked before the read
    /// (`readerMayPassTheVideoCap`, `isHoldingTheClock`), and a packet that was read is
    /// kept, so the queue may hold one more than its bound says. The one failure is a copy
    /// that cannot be made (out of memory), which fails the stream like a failed read.
    ///
    /// - Returns: whether the packet was set aside; `false` for a film, with the queue
    ///   switched off, and when the packet is to be decoded now.
    private func deferVideoPacketIfNeeded(_ packet: UnsafeMutablePointer<AVPacket>) throws -> Bool {
        guard live != nil, deferredVideo.isOn else { return false }
        guard !deferredVideo.isEmpty || decodedQueueIsFull(clockIsHeld: clockIsHeld) else { return false }
        // The stream's own time base turns the packet's decode time into seconds (the span bound);
        // a transport stream's is 1/90000, which a source with no stream to ask is taken to have.
        var timeBase = AVRational(num: 1, den: 90_000)
        if let input, let stream = input.pointee.streams[Int(packet.pointee.stream_index)] {
            timeBase = stream.pointee.time_base
        }
        try deferredVideo.append(packet, timeBase: timeBase)
        return true
    }

    /// Live only, at the top of every pass of the feed loop (after the sinks were
    /// served, before anything is read): the picture packets that were set aside are
    /// decoded **in the order they came**, for as long as the decoded pictures have
    /// room (`decodedQueueIsFull`). They go first: nothing read after them is decoded
    /// before they are.
    ///
    /// A packet taken out is freed whether its decode throws or not. A **rejoin** (the
    /// join of a live source put back on after the decoder was reopened, `joiningVideo`)
    /// ends the queue: what was set aside belongs to the decoder that was thrown away and
    /// refers to pictures the new one never saw, as the packets the join skips do. They are
    /// freed, and counted with the join's own skipped video packets (`skippedPackets`) -
    /// not dropped silently.
    private func decodeDeferredVideo() throws {
        guard live != nil else { return }
        while !stopped, !deferredVideo.isEmpty {
            if joiningVideo {
                let skipped = deferredVideo.count
                releaseDeferredVideo()
                stateLock.withLock { storedSkippedVideoPackets += skipped }
                return
            }
            if decodedQueueIsFull(clockIsHeld: clockIsHeld) { return }
            guard let packet = deferredVideo.popFirst() else { return }
            defer { deferredVideo.free(packet) }
            // Through the one decode place (`decodeVideoPacket`): a decoder reopened after a
            // hardware failure on a packet set aside asks for its rejoin here too, and the
            // branch above frees what is left behind it on the next turn.
            try decodeVideoPacket(packet)
        }
    }

    /// Live only: free every picture packet that was set aside. For every place that
    /// loses the position they belong to - a flush, a seek, a rewind for a track switch,
    /// an error, the teardown - and nowhere else: a track switch that could not rewind
    /// the demuxer keeps them, they are the next pictures in line.
    private func releaseDeferredVideo() {
        guard !deferredVideo.isEmpty else { return }
        deferredVideo.releaseAll()
    }

    /// Live only: tell the counters what this pass of the feed loop did about the reader
    /// (`LiveCounters.heldByVideoCap`, `deferredLimitHit`) - taken only when the answer
    /// changes, so that the counters' lock is not taken once per pass.
    private func noteReaderHeld(byVideoCap: Bool, byDeferredLimit: Bool) {
        guard let counterGauge,
              byVideoCap != reportedHeldByVideoCap || byDeferredLimit != reportedDeferredLimitHit
        else { return }
        reportedHeldByVideoCap = byVideoCap
        reportedDeferredLimitHit = byDeferredLimit
        counterGauge.readerHeld(byVideoCap: byVideoCap, byDeferredLimit: byDeferredLimit)
    }

    /// Live only: an audio buffer is with the audio renderer; the counters measure it
    /// against the one before it (`lastEnqueuedAudioEnd`, which has not moved yet) and
    /// against the clock, if it runs.
    private func noteAudioEnqueued(_ delivered: CMSampleBuffer, end: CMTime) {
        guard let counterGauge else { return }
        let start = CMSampleBufferGetPresentationTimeStamp(delivered)
        guard start.isValid, end.isValid else { return }
        let clock = timeline.currentTime
        counterGauge.audioEnqueued(
            start: CMTimeGetSeconds(start),
            end: CMTimeGetSeconds(end),
            previousEnd: lastEnqueuedAudioEnd.isValid ? CMTimeGetSeconds(lastEnqueuedAudioEnd) : nil,
            clock: timeline.rate > 0 && clock.isValid ? CMTimeGetSeconds(clock) : nil
        )
    }

    /// Live only: a packet the demuxer flagged corrupt (a transmission error), by stream.
    private func noteCorruptFlag(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard let counterGauge, (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0 else { return }
        let stream = Int32(packet.pointee.stream_index)
        if stream == videoStreamIndex {
            counterGauge.corruptPacket(video: true)
        } else if stream == audioStreamIndex {
            counterGauge.corruptPacket(video: false)
        }
    }

    /// Live only: the feed loop has come round with nothing to read. AVFoundation
    /// calls the renderers' request block again at once while a renderer is
    /// ready, so returning immediately is a busy loop (`LiveTuning.pumpBackoffMilliseconds`).
    /// A film's loop returns as it always did.
    private func pauseFeedLoop() {
        guard let live, live.pumpBackoffMilliseconds > 0 else { return }
        timing.pause(live.pumpBackoffMilliseconds)
    }

    /// Live only: a decoded picture went to the display layer, and the queue is
    /// shorter by it.
    private func noteVideoLeftTheQueue() {
        publishHeldPictures()
        guard !reportedFirstPictureEnqueued else { return }
        reportedFirstPictureEnqueued = true
        emit(.firstPictureEnqueued)
    }

    /// Live only: a decoded audio buffer is with the audio renderer. Once the
    /// clock runs, one that ends before it is late — the renderer drops it. The
    /// buffers come in presentation order, so the late ones are the first ones
    /// after the start and the first buffer in time ends the run: that is when it
    /// is reported (if there was one), and the question is closed — nothing is
    /// read off the clock for the rest of the stream.
    private func noteAudioDelivered(end: CMTime) {
        guard !audioLateSettled, end.isValid, timeline.rate > 0 else { return }
        if end < timeline.currentTime {
            lateAudioBuffers += 1
            return
        }
        audioLateSettled = true
        if lateAudioBuffers > 0 { emit(.audioLate(count: lateAudioBuffers)) }
    }

    /// Live only: decoded audio is in hand up to the end of `sampleBuffer`. The
    /// gate opens on it when it covers the first picture.
    private func noteDecodedAudio(_ sampleBuffer: CMSampleBuffer) {
        guard let startGate else { return }
        let end = Self.presentationEnd(of: sampleBuffer)
        guard end.isValid else { return }
        let opener = startGate.decodedAudio(end: end) {
            timeline.setRate(1, time: timeline.currentTime)
        }
        if let opener { emit(.clockStarted(by: opener)) }
    }

    /// Live only: a video packet is about to go to the decoder. The first one
    /// flagged as a keyframe is the first a decoder can start from; the first one
    /// of all is the one the log says what it held (`LiveEvent.firstAccessUnit`) -
    /// the same packet when the join waited for a keyframe, which is the usual case.
    private func noteVideoPacket(_ packet: UnsafeMutablePointer<AVPacket>) throws {
        let startable = !reportedFirstStartablePacket && (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        if startable {
            reportedFirstStartablePacket = true
            emit(.firstStartablePacket)
        }
        try noteFirstAccessUnit(packet)
        if startable { reportJoinIfOver() }
    }

    /// Live only: says once what the first packet the decoder is given holds. The
    /// scan is of the bytes of that one packet, never of a later one: a stream's
    /// first picture is where a start goes wrong, and a line per packet would be a
    /// cost on every one for the sake of the first.
    private func noteFirstAccessUnit(_ packet: UnsafeMutablePointer<AVPacket>) throws {
        guard !reportedFirstAccessUnit else { return }
        reportedFirstAccessUnit = true
        let summary = scan(packet)
        emit(.firstAccessUnit(
            key: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
            idr: summary?.hasIDR ?? false, sps: summary?.hasSPS ?? false, pps: summary?.hasPPS ?? false,
            byteCount: Int(packet.pointee.size)
        ))
        // The packet is not decoded yet (the caller decodes it after this returns), so a stream
        // whose SPS only this packet carries is routed before its first decode.
        try routeByAccessUnit(Self.bytes(of: packet))
    }

    /// The bytes of a packet, an empty buffer for one with none.
    private static func bytes(of packet: UnsafeMutablePointer<AVPacket>) -> UnsafeBufferPointer<UInt8> {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: UnsafePointer(data), count: Int(packet.pointee.size))
    }

    /// Live H.264 only: the route by the SPS in the stream's **extradata** (an MP4 or Matroska
    /// file's `avcC`, or the Annex B record a probe extracted from a transport stream). A stream
    /// the probe found no extradata for, and one whose SPS cannot be read, is decided - or not -
    /// by the first packet (`routeByAccessUnit`).
    private func routeByExtradata(of stream: UnsafeMutablePointer<AVStream>) throws {
        guard videoScanCodec == .h264 else { return }
        let parameters = stream.pointee.codecpar.pointee
        guard let extradata = parameters.extradata, parameters.extradata_size > 0 else { return }
        try routeByParameterSets(AnnexBScan.firstSPS(inExtradata: UnsafeBufferPointer(
            start: UnsafePointer(extradata), count: Int(parameters.extradata_size)
        )))
    }

    /// Live H.264 only: the route by the SPS in the **first access unit the decoder is given**
    /// - for a stream whose probe ended before the first parameter sets came, the join's
    /// keyframe is the first place they are - and then says what has been decided
    /// (`reportRoute`), whichever way it was decided: right behind `firstAccessUnit`, before the
    /// first picture.
    private func routeByAccessUnit(_ bytes: UnsafeBufferPointer<UInt8>) throws {
        if !routedByParameterSets, videoScanCodec == .h264 {
            try routeByParameterSets(AnnexBScan.firstSPS(in: bytes))
        }
        reportRoute()
    }

    /// What the SPS says about the coding of the pictures decides the decoder's route
    /// (`SoftwareVideoDecoder.routeForInterlacedCoding`): coded as fields, it is the CPU's,
    /// with the deinterlacer, and VideoToolbox is never tried. A progressive stream is left
    /// as it was, and an SPS that could not be read decides nothing.
    private func routeByParameterSets(_ facts: H264SPSFacts) throws {
        guard !routedByParameterSets, let interlacedCoding = facts.interlacedCoding,
              let decoder = videoDecoder else { return }
        routedByParameterSets = true
        var hardwareOff = false
        if interlacedCoding { hardwareOff = try decoder.routeForInterlacedCoding() }
        pendingRouteEvent = .routedByParameterSets(
            interlacedCoding: interlacedCoding, hardwareOff: hardwareOff, width: facts.width, height: facts.height
        )
    }

    private func reportRoute() {
        guard let event = pendingRouteEvent else { return }
        pendingRouteEvent = nil
        emit(event)
    }

    /// The NAL scan that fits a codec: H.264 and HEVC are the two whose parameter sets
    /// travel in the stream; for any other codec there is nothing to look for.
    static func scanCodec(for codec: AVCodecID) -> AnnexBScan.Codec? {
        if codec == AV_CODEC_ID_H264 { return .h264 }
        if codec == AV_CODEC_ID_HEVC { return .hevc }
        return nil
    }

    /// What a video packet's bytes say about themselves (`AnnexBScan`), or `nil` for
    /// a codec that has no NAL units to look into (MPEG-2, VP9) and a packet with no
    /// bytes.
    private func scan(_ packet: UnsafeMutablePointer<AVPacket>) -> AccessUnitSummary? {
        guard let codec = videoScanCodec, let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        return AnnexBScan.summary(
            of: UnsafeBufferPointer(start: UnsafePointer(data), count: Int(packet.pointee.size)), codec: codec
        )
    }

    /// Live only: says once what the join did not feed to a decoder, when it is
    /// over on both streams — the video at its first keyframe, the audio at its
    /// first decoded buffer — so both numbers are final. The audio of a live
    /// multiplex usually starts after the keyframe, and a count taken at the
    /// keyframe would say 0 for the packet that comes right behind it.
    private func reportJoinIfOver() {
        guard !reportedSkippedPackets, live?.skipUndecodableBeforeFirstKeyframe == true,
              !joiningVideo, !joiningAudio else { return }
        reportedSkippedPackets = true
        let skipped = skippedPackets
        emit(.skippedPackets(video: skipped.video, audio: skipped.audio))
    }

    /// Whether the join of a stream must find its parameter sets in the stream: H.264
    /// and HEVC are the codecs whose parameter sets travel in the bitstream, and a
    /// probe that found none (`extradata_size == 0`: its analysis ended before the
    /// first came) has left the decoder without them.
    static func joinNeedsParameterSets(codec: AVCodecID, extradataSize: Int) -> Bool {
        scanCodec(for: codec) != nil && extradataSize == 0
    }

    /// The start budget of this load (`LiveTuning.startBudgetMilliseconds`), counted
    /// from the host's own start of it (`load(probed:...loadStartedAt:)`).
    private var startBudget: LiveStartBudget {
        LiveStartBudget(loadStart: loadStartReference, budgetMilliseconds: live?.startBudgetMilliseconds ?? 0)
    }

    /// The budget's deadline, **while there is no picture**: it bounds a start and
    /// nothing after it. A join begun anew after the first picture (`rejoinVideo`) has
    /// its own limits, and a deadline that passed seconds ago is not one of them.
    private var startDeadline: UInt64? {
        reportedFirstPictureDecoded ? nil : startBudget.deadline
    }

    /// The join's rule for a video packet it is still looking for its start in
    /// (`AnnexBScan.joinDecision`). Only a keyframe the rule is about is looked
    /// into: a packet that is not one is passed over on its flag, as it always was.
    private func joinDecision(for packet: UnsafeMutablePointer<AVPacket>) -> AnnexBScan.JoinDecision {
        let isKeyframe = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        return AnnexBScan.joinDecision(
            isKeyframe: isKeyframe, needsParameterSets: joinNeedsParameterSets,
            summary: isKeyframe && joinNeedsParameterSets ? scan(packet) : nil, codec: videoScanCodec
        )
    }

    /// The wait for a keyframe that carries the parameter sets ends - at
    /// `parameterSetWaitMilliseconds` after the first video packet, or at the start
    /// budget's deadline if that is earlier (`LiveStartBudget`) - and a join that has
    /// not found one by then is a **named failure**. Without it the host's own limit
    /// for "no picture yet" fires first, and the log shows its collective timeout
    /// instead of the cause.
    ///
    /// Asked of the packets that are passed over, never of the one that joins: a
    /// keyframe that does carry them and comes late is still a picture, and the host's
    /// limit is the judge of whether it is too late.
    private func failIfParameterSetWaitIsOver() throws {
        guard joinNeedsParameterSets, let started = parameterSetWaitStartedAt, let live else { return }
        let end = LiveStartBudget.parameterSetWaitEnd(
            firstVideoPacketAt: started, waitMilliseconds: live.parameterSetWaitMilliseconds,
            deadline: startDeadline
        )
        guard timing.now() >= end else { return }
        reportSkippedForParameterSets()
        throw Failure.noParameterSets
    }

    /// Live only: says once how many keyframes the join passed over for want of
    /// parameter sets - when the video join ends, at the keyframe that joined or at the
    /// failure of the wait - and says nothing when there were none.
    private func reportSkippedForParameterSets() {
        guard !reportedSkippedForParameterSets else { return }
        let count = stateLock.withLock { storedSkippedForParameterSets }
        guard count > 0 else { return }
        reportedSkippedForParameterSets = true
        emit(.skippedWaitingForParameterSets(count: count))
    }

    /// The one place a video packet goes to the decoder. A live source's decoder that
    /// had to be reopened after a hardware failure says so (`consumeRejoin`), and the
    /// join starts again.
    private func decodeVideoPacket(_ packet: UnsafeMutablePointer<AVPacket>) throws {
        try videoDecoder?.decode(packet, emit: acceptVideo)
        if live != nil, videoDecoder?.consumeRejoin() == true { rejoinVideo() }
    }

    /// Live only: the decoder was reopened - VideoToolbox once more, or the CPU after
    /// it gave up - and has never seen this stream's parameter sets; the packet that
    /// failed was the one that carried them, and is gone. The join begins again, so
    /// that the new decoder starts at a keyframe that carries what it needs (the rule
    /// of `joinNeedsParameterSets` applies as it did to the first start) and not on
    /// the pictures that follow, which refer to a keyframe it never saw. A source that
    /// does not join (`LiveTuning.skipUndecodableBeforeFirstKeyframe` off) is not made
    /// to start.
    private func rejoinVideo() {
        guard live?.skipUndecodableBeforeFirstKeyframe == true else { return }
        joiningVideo = true
        parameterSetWaitStartedAt = nil
    }

    /// Live only: what the host may read about the pictures the pipeline holds
    /// (`pendingVideoBytes`, `decodedFootprint`). The pool's floor is only known
    /// for the CPU route, whose pictures come from a pool of
    /// `PixelBufferTransfer.minimumBufferCount` buffers of this size.
    private func publishHeldPictures() {
        guard let heldPictures else { return }
        let floor = videoDecoder?.route == .softwareCopy
            ? PixelBufferTransfer.minimumBufferCount * lastVideoFrameBytes
            : 0
        heldPictures.publish(pendingBytes: heldVideoBytes, poolFloorBytes: floor)
    }

    /// Live only: say what happened (`onLiveEvent`). Never under a lock.
    private func emit(_ event: LiveEvent) {
        guard live != nil, let handler = onLiveEvent else { return }
        handler(event)
    }

    /// The state moves only from one a host could have played or paused in. The
    /// live transport calls (`playLive`, `pauseLive`) run on the caller's thread,
    /// so a `stop()` can have come between their check and their change, and the
    /// change must not turn an idle pipeline back into a playing one. Returns
    /// whether it moved; **the caller tells `onStateChange`**, outside every lock
    /// (the live transport calls move the state inside the gate's lock).
    private func moveStateIfResumable(to newState: State) -> Bool {
        stateLock.withLock {
            guard storedState == .paused || storedState == .playing, storedState != newState else { return false }
            storedState = newState
            return true
        }
    }

    /// What a decoded frame costs in memory: the pixel buffer's planes as
    /// allocated (stride × height, so padding counts — it is real memory).
    /// Falls back to width × height × 1.5 for a buffer with no image (never
    /// the case on this path, but the cap must not become zero if it were).
    private static func decodedByteCount(of sampleBuffer: CMSampleBuffer) -> Int {
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return 0 }
        if CVPixelBufferIsPlanar(image) {
            var total = 0
            for plane in 0..<CVPixelBufferGetPlaneCount(image) {
                total += CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                    * CVPixelBufferGetHeightOfPlane(image, plane)
            }
            if total > 0 { return total }
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(image)
        if rowBytes > 0 { return rowBytes * CVPixelBufferGetHeight(image) }
        return CVPixelBufferGetWidth(image) * CVPixelBufferGetHeight(image) * 3 / 2
    }

    /// PTS + duration, or the PTS alone when the buffer carries no duration.
    private static func presentationEnd(of sampleBuffer: CMSampleBuffer) -> CMTime {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        guard pts.isValid else { return .invalid }
        return duration.isValid && duration > .zero ? pts + duration : pts
    }

    // MARK: - End of playout

    /// Every buffer is with the renderers; `.ended` must still wait until the
    /// speaker has finished the last one. Firing it on the last enqueue — as
    /// this pipeline once did — cut off roughly the renderer's queue depth of
    /// audio, half a second on AAC, because hosts tear down on `.ended`. So
    /// the synchronizer is asked to call back when its clock reaches the last
    /// presentation end, and only that callback flips the state.
    private func scheduleEndedIfNeeded() {
        guard state != .ended, endObserver == nil else { return }
        var end: CMTime = lastEnqueuedVideoEnd
        if lastEnqueuedAudioEnd.isValid, !end.isValid || lastEnqueuedAudioEnd > end {
            end = lastEnqueuedAudioEnd
        }
        guard end.isValid else {
            // Nothing was ever enqueued (an empty source): there is no
            // presentation to wait for.
            setState(.ended)
            return
        }
        let generation = endGeneration
        endObserver = timeline.observeBoundary(end, on: feedQueue) { [weak self, end] in
            guard let self, !self.stopped, self.endGeneration == generation else { return }
            self.endObserver = nil
            // A seek in between cancelled the observer, so reaching here
            // means the same run reached its end.
            self.timeline.setRate(0, time: end)
            self.setState(.ended)
        }
    }

    private func cancelEndObserver() {
        endGeneration &+= 1
        if let endObserver {
            timeline.cancelBoundaryObserver(endObserver)
        }
        endObserver = nil
    }

    // MARK: - Memory pressure

    /// Shrink under pressure instead of being killed under it. The pending
    /// window drops to the minimum that still decouples the renderers, and the
    /// pixel pool returns its idle buffers — those are the two allocations
    /// this pipeline owns that are not already bounded by the renderers.
    private func installMemoryPressureSource() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical, .normal], queue: feedQueue
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let event = source.data
            if event.contains(.critical) || event.contains(.warning) {
                self.underMemoryPressure = true
                self.videoDecoder?.releaseIdlePixelBuffers()
            } else if event.contains(.normal) {
                self.underMemoryPressure = false
                // Depth is back; the next pull refills it.
                self.pump()
            }
        }
        source.activate()
        memoryPressureSource = source
    }

    // MARK: - Renderer failure

    /// A renderer that failed (the app came back from the background with its
    /// decode session gone, a `requiresFlushToResumeDecoding` on the display
    /// layer, an audio route change the renderer did not survive) shows black
    /// or goes silent for good unless it is flushed and re-fed — the samples
    /// it holds are not coming back. Recover by flushing everything, seeking
    /// to where the clock is, and priming again as a `seek` would; give up
    /// after three in ten seconds, because a renderer that fails on every
    /// re-prime is telling us something a fourth attempt will not fix.
    private func recoverRenderers() {
        guard input != nil, !stopped, storedStateIsResumable else { return }
        let now = ContinuousClock.now
        rendererRecoveries.removeAll { now - $0 > .seconds(10) }
        rendererRecoveries.append(now)
        guard rendererRecoveries.count <= 3 else {
            fail(Failure.rendererFailed)
            return
        }
        let resumeAt = timeline.currentTime.isValid ? timeline.currentTime : anchorTime
        performSeek(to: resumeAt, forceRefill: true)
    }

    private func observeRendererFailures() {
        videoSink.observeFailure(on: feedQueue) { [weak self] in self?.recoverRenderers() }
        audioSink.observeFailure(on: feedQueue) { [weak self] in self?.recoverRenderers() }
    }

    private func readAndDecodeOnePacket() throws {
        guard let input, let packet else { return }
        forwardLibavLines()

        let readResult = av_read_frame(input, packet)
        if readResult == swift_AVERROR_EOF() {
            reachedEOF = true
            // A container that never stated its duration has now been read to
            // the end, and the furthest packet end IS the duration — the one
            // moment the pipeline can stop answering nil honestly (#58).
            if maxSeenPacketEndSeconds > 0,
               stateLock.withLock({ storedDurationSeconds == nil }) {
                stateLock.withLock { storedDurationSeconds = maxSeenPacketEndSeconds }
            }
            // Drain the decoders: a frame-threaded decoder holds several frames
            // at EOF, and they are real picture. Audio's tail is a few small
            // buffers; video's is pulled a frame at a time by `pump`, under
            // the byte cap.
            videoTailPending = videoDecoder != nil
            try audioDecoder?.decode(nil, emit: acceptAudio)
            return
        }
        try FFmpegError.check(readResult, "av_read_frame")
        defer { av_packet_unref(packet) }
        if live != nil { noteCorruptFlag(packet) }

        // The duration is knowledge, not a constant: the header may not have
        // carried one at `load`, and libavformat can learn it later. While the
        // answer is still nil, keep looking — one comparison per packet, and
        // it stops mattering the moment either source of truth lands (#58).
        if stateLock.withLock({ storedDurationSeconds == nil }) {
            let known = input.pointee.duration
            if known != swift_AV_NOPTS_VALUE(), known > 0 {
                stateLock.withLock { storedDurationSeconds = Double(known) / Double(AV_TIME_BASE) }
            }
            let streamIndex = Int(packet.pointee.stream_index)
            if packet.pointee.pts != swift_AV_NOPTS_VALUE(),
               streamIndex < Int(input.pointee.nb_streams),
               let stream = input.pointee.streams[streamIndex] {
                let end = Double(packet.pointee.pts + max(packet.pointee.duration, 0))
                    * av_q2d(stream.pointee.time_base)
                if end > maxSeenPacketEndSeconds { maxSeenPacketEndSeconds = end }
            }
        }

        if let stream = input.pointee.streams[Int(packet.pointee.stream_index)],
           let kind = SubtitleRenditionSet.kind(for: stream.pointee.codecpar.pointee.codec_id) {
            subtitleCues.ingest(packet, timeBase: stream.pointee.time_base, kind: kind,
                                // On the source axis the store prunes on: a delayed cue
                                // is still on screen until its end plus the delay.
                                currentTime: clockAnchored
                                    ? CMTimeGetSeconds(timeline.currentTime) - subtitleDelaySeconds : .nan,
                                playResolution: SubtitleRenditionSet.playResolution(of: stream.pointee.codecpar, kind: kind))
        }

        // A join that waits for parameter sets has an end (`failIfParameterSetWaitIsOver`),
        // and it is looked for on every packet, not only the video ones: a source whose
        // picture has gone quiet while its sound goes on must not hold the wait open.
        if joiningVideo, Int32(packet.pointee.stream_index) != videoStreamIndex {
            try failIfParameterSetWaitIsOver()
        }

        switch Int32(packet.pointee.stream_index) {
        case videoStreamIndex:
            if joiningVideo {
                // A live join: the packets before the first keyframe reference
                // pictures nobody has seen, so they do not go to the decoder at
                // all. The flag is libavformat's (the random access indicator or
                // a recovery point of the TS, or the parser's own verdict), and
                // from the first flagged packet on `joiningVideo` is gone for good
                // — what the decoder rejects after that is an error, as for a
                // film. (A stream that never flags a keyframe shows no picture
                // here; that is for the host's own no-picture limit to catch.)
                //
                // A stream the probe left without parameter sets asks more of the
                // keyframe: its bytes must carry them (`joinNeedsParameterSets`),
                // and the keyframes that do not are skipped and counted - up to
                // the wait's end, which is a named failure and not the host's
                // collective timeout.
                if joinNeedsParameterSets, parameterSetWaitStartedAt == nil {
                    parameterSetWaitStartedAt = timing.now()
                }
                let decision = joinDecision(for: packet)
                guard decision == .join else {
                    stateLock.withLock {
                        storedSkippedVideoPackets += 1
                        if decision == .skipWaitingForParameterSets { storedSkippedForParameterSets += 1 }
                    }
                    try failIfParameterSetWaitIsOver()
                    return
                }
                joiningVideo = false
                reportSkippedForParameterSets()
            }
            if live != nil { try noteVideoPacket(packet) }
            if live != nil, try deferVideoPacketIfNeeded(packet) { return }
            try decodeVideoPacket(packet)
        case audioStreamIndex:
            if live != nil, audioHasStarted, !joiningAudio {
                try decodeAudioAfterTheJoin(packet)
            } else if try audioDecoder?.decode(packet, emit: acceptAudio, tolerateUndecodable: joiningAudio) == true {
                // Dropped while joining. Past the cap this is not a join any more.
                let dropped = stateLock.withLock { () -> Int in
                    storedDroppedAudioPackets += 1
                    return storedDroppedAudioPackets
                }
                if dropped >= Self.maxDroppedAudioPackets {
                    joiningAudio = false
                    // The audio's join ends here too, by giving up: the host is told
                    // what the join cost before the packet after this one is the error.
                    if live != nil { reportJoinIfOver() }
                }
            }
        default:
            break   // a stream we didn't select (second audio track, subtitles)
        }
    }

    /// Live only, once the audio decoder has produced its first buffer: a packet it cannot decode
    /// (damaged on the way; for AC-3 the code of a device log, -16976906) is **thrown away** and the stream
    /// plays on - the sound has a hole of that packet's length, its place in the timeline is kept
    /// (`SoftwareAudioDecoder.decodeDiscardingUndecodable`), the picture is untouched - instead of
    /// ending the whole session, picture included, as an error after the join always did.
    ///
    /// Bounded (`AudioDropLedger`): at most 64 packets within ten seconds. The one after that is not
    /// thrown away: the stream ends with **the error the decoder gave**, exactly as it did before, so
    /// that a stream that keeps losing packets is told as the broken stream it is. Counted
    /// (`LiveCounters.discardedAudioPackets`) and told (`LiveEvent.audioPacketDiscarded`: the
    /// first, then at most one line in ten seconds, and once more with the one that ends the stream).
    /// Nothing about the packet's content leaves here.
    private func decodeAudioAfterTheJoin(_ packet: UnsafeMutablePointer<AVPacket>) throws {
        if let ended = audioDropEndedWith { throw ended }
        guard let rejection = try audioDecoder?.decodeDiscardingUndecodable(packet, emit: acceptAudio) else { return }
        let now = timing.now()
        let sinceStart = now >= loadStartReference ? Int((now - loadStartReference) / 1_000_000) : 0
        let markedCorrupt = (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0
        switch audioDropLedger.record(at: now) {
        case .discard(let say):
            counterGauge?.audioPacketDiscarded()
            if say {
                emit(.audioPacketDiscarded(
                    total: audioDropLedger.total, sinceStartMilliseconds: sinceStart, markedCorrupt: markedCorrupt))
            }
        case .giveUp:
            audioDropEndedWith = rejection
            emit(.audioPacketDiscarded(
                total: audioDropLedger.total, sinceStartMilliseconds: sinceStart, markedCorrupt: markedCorrupt))
            throw rejection
        }
    }

    private func acceptVideo(_ sampleBuffer: CMSampleBuffer) throws {
        if live != nil, !reportedFirstPictureDecoded {
            reportedFirstPictureDecoded = true
            emit(.firstPictureDecoded)
            // What the picture itself says about its fields and its size, from the decoder,
            // which read it off the decoded frame (`firstPictureFields`). Right behind the
            // moment, once, and nothing waits for it.
            if let facts = videoDecoder?.firstPicture { emit(facts.event) }
        }
        // A track switch's rewind re-decodes frames the renderer already
        // holds; re-enqueuing them would make the video path a participant in
        // an audio-only operation. Drop up to the watermark, then stand down.
        if discardVideoUpTo.isValid {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if pts.isValid, pts <= discardVideoUpTo {
                // A seek's window is bounded: a keyframe further before the
                // target than the cap means decoding seconds of picture
                // nobody sees, on exactly the codecs (MPEG-2 broadcast, VC-1)
                // where CPU decode is slowest. Then show from the keyframe —
                // late, but at once. Decided on the FIRST decoded frame, so a
                // too-long window costs nothing before it is abandoned. A
                // track switch's window is never bounded: those frames ARE on
                // screen already.
                if seekDiscardOrigin == nil { seekDiscardOrigin = pts }
                if discardIsBounded, let origin = seekDiscardOrigin,
                   CMTimeGetSeconds(discardVideoUpTo - origin) > pacing.maxSeekDiscardSeconds {
                    discardVideoUpTo = .invalid
                    discardAudioBefore = .invalid
                } else {
                    return
                }
            } else {
                discardVideoUpTo = .invalid
            }
        }
        anchorClock(on: sampleBuffer)
        appendPendingVideo(sampleBuffer)
    }

    private func acceptAudio(_ sampleBuffer: CMSampleBuffer) throws {
        // The audio decoder has locked on: what it rejects from here on is not a join
        // (`joiningAudio`) but - live - a packet to throw away within a budget, or - a film -
        // an error (`audioHasStarted`).
        joiningAudio = false
        audioHasStarted = true
        if live != nil { reportJoinIfOver() }
        // The switch's rewind lands on a keyframe before the clock's present;
        // the new track's audio from that gap must not reach the renderer
        // (late while playing, a stale burst on resume while paused).
        if discardAudioBefore.isValid {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            let end = duration.isValid ? pts + duration : pts
            if end.isValid, end <= discardAudioBefore { return }
            discardAudioBefore = .invalid
        }
        // Video anchors the clock when there is video: starting the clock at an
        // audio buffer that precedes the first frame (common — audio leads in
        // most interleaves) would put the first frames in the clock's past.
        if videoDecoder == nil {
            anchorClock(on: sampleBuffer)
        }
        pendingAudio.append(sampleBuffer)
        if live != nil { noteDecodedAudio(sampleBuffer) }
    }

    /// Park the master clock on the first buffer of a run (load, or after a
    /// seek). Rate stays where it is: `play()` starts it, and a seek that was
    /// playing restarts it once the queues are refilled.
    private func anchorClock(on sampleBuffer: CMSampleBuffer) {
        guard !clockAnchored else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard time.isValid else { return }
        anchorTime = time
        clockAnchored = true
        timeline.setRate(0, time: time)
        // After the clock is parked on it, so a `play()` that finds the anchor
        // finds the clock there too. A live hold that was waiting for exactly this
        // picture (the sound had come first, or the hold's limit had run out with
        // no picture to start on) starts the clock here, AT the anchor — and the
        // start is reported after the gate's lock is gone, before the picture
        // itself has been handed to the display layer.
        let opener = startGate?.anchored(at: time, start: { timeline.setRate(1, time: time) })
        if let opener { emit(.clockStarted(by: opener)) }
    }

    private var storedStateIsResumable: Bool {
        switch state {
        case .paused, .playing: return true
        case .idle, .loading, .ended, .failed: return false
        }
    }

    private func fail(_ error: any Error) {
        // A live clock must not start after this (a held gate's timer, a `play()`).
        startGate?.deactivate()
        endLibavScope()   // libav's last words reach the host's log before the failure does
        // A read or decode error ends the session: the renderers keep whatever
        // they were given (so the last second still plays out) and the state
        // tells the host to route elsewhere.
        videoSink.stopRequestingSamples()
        audioSink.stopRequestingSamples()
        timeline.setRate(0, time: timeline.currentTime)
        // Live only: the picture packets set aside will not be decoded now - the session
        // is over - and an episode of the reader standing still ends with it.
        releaseDeferredVideo()
        noteReaderHeld(byVideoCap: false, byDeferredLimit: false)
        failureError = error
        setState(.failed)
    }

    /// The terminal error, if any. Polled by a host that saw `.failed`.
    public private(set) var failureError: (any Error)?

    // MARK: - Teardown

    private func teardown() {
        endLibavScope()
        cancelEndObserver()
        subtitleCues.reset()
        stateLock.withLock { storedSelectedSubtitleStreamIndex = nil }
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        videoDecoder?.close()
        videoDecoder = nil
        audioDecoder?.close()
        audioDecoder = nil
        clearPendingVideo()
        pendingAudio.removeAll()
        timeline.detach(videoSink)
        timeline.detach(audioSink)
        if packet != nil {
            av_packet_free(&packet)
        }
        if input != nil {
            // The guard's callback runs on the teardown reads too (a tail
            // request being torn down), and it holds an unretained pointer —
            // keep the guard alive through the close.
            let readGuard = stateLock.withLock { interruptGuard }
            withExtendedLifetime(readGuard) {
                avformat_close_input(&input)
            }
        }
        adoptedSource = nil
        stateLock.withLock { interruptGuard = nil }
        videoStreamIndex = -1
        audioStreamIndex = -1
        stateLock.withLock { storedSelectedAudioStreamIndex = -1 }
    }

    private func setState(_ newState: State) {
        let changed: Bool = stateLock.withLock {
            guard storedState != newState else { return false }
            storedState = newState
            return true
        }
        guard changed else { return }
        onStateChange?(newState)
    }
}
