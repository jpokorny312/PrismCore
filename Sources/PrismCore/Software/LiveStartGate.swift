import Foundation
import CoreMedia

/// When the clock of a live source may start (`LiveTuning.Gate`).
///
/// A live multiplex carries a channel's audio later than the picture of the
/// same timestamp, so the clock is not started at `play()` but when decoded audio
/// reaches `marginMilliseconds` past the first picture — or, failing that, when
/// `maxWaitMilliseconds` have passed, or when the pictures held meanwhile reach
/// `holdFrames` / `holdBytes`. Whoever wins starts the clock **once**; the others
/// find the gate open and do nothing.
///
/// One per live pipeline (a film has none, and takes no lock for it — the
/// pipeline asks only when it has been given a `LiveTuning`). It is a small state
/// machine under one lock because four different threads ask it:
///
/// - the feed queue: decoded audio arrives, the first picture anchors the clock,
///   the reader asks whether to go on reading while the clock is held, and a seek
///   ends (`seekEnded`);
/// - the caller of `play()` and `pause()`, which for a live source act from the
///   caller's thread (the feed queue of a live source is parked inside
///   `av_read_frame` and would serve them late);
/// - the gate's timer, a global queue;
/// - `stop()` and the failure path, which switch the gate off for good.
///
/// **The clock is started under the lock.** The `start` closures given to the
/// methods below run with the lock held, in the same breath as the decision they
/// belong to; that is what makes "a pause that comes after a start stops the
/// clock, and a pause that comes before it keeps the start from happening" true
/// without a second lock. A closure must not call back into the gate. Events are
/// the caller's to emit, *after* the call returns and the lock is gone. The same
/// holds for the pipeline's state: `play`, `pause` and `seekEnded` are the three
/// things that start or stop the clock *because of what the host asked for*, and
/// the pipeline changes (or reads) its state inside their closures, so that the
/// state and the clock cannot be told apart in two halves by a seek that ends
/// meanwhile. The lock order is this lock, then the pipeline's `stateLock`
/// (never the other way round).
///
/// **No picture, no start.** The clock starts at the first picture's time (the
/// *anchor*), never at another: a clock started where there is no picture yet
/// would be parked on the first picture when it comes, and nothing would start
/// it again. So a source with both tracks whose first picture has not come when
/// `play()` does (the sound came first, and `load` stopped at the sound's cap)
/// *holds*; and whichever of the limits is reached while there is no picture
/// waits for one: the clock then starts **at the anchor**, the moment there is
/// one (`anchored`), by the limit that was reached. A source with one track has
/// nothing to wait for (`GateOpener.noGate`).
///
/// **What a hold costs.** While the clock is held the pipeline's reader goes on
/// past every cap it has, because the sound is behind the picture in the stream
/// and a reader that stops never sees it.
///
/// - The caps a film shrinks under memory pressure (a quarter of the byte cap, a
///   video depth of 2) are lifted too, and **the hold's own cap does not shrink
///   under pressure either**: `holdFrames` and `holdBytes` (96 pictures and
///   128 MiB by default) are the same however the system feels. What catches
///   memory pressure during a hold is not this gate but the host's memory guard
///   (`pendingVideoBytes`, `decodedFootprint`).
/// - Decoded audio collects in the pipeline's pending audio with **no count limit
///   of its own**. What bounds it is how long the hold lasts: at most
///   `maxWaitMilliseconds` of input once there is a picture to start the clock on
///   (a live input arrives in real time, so that is that much audio: 1.5 s of
///   stereo at 48 kHz is about 0.6 MB decoded, a 5.1 channel one about 1.7 MB) —
///   and, indirectly, `holdFrames` / `holdBytes`, which end the hold as soon as
///   the pictures held reach them, because the reader reads on only while it holds.
/// - **Before the first picture the hold has no deadline**: the clock has nothing
///   to start on, and a reader that stopped would never see the picture. That
///   span ends with the picture, or with the host's `stop()` — the host's own
///   limit for a source that shows no picture is what bounds it.
final class LiveStartGate: @unchecked Sendable {

    /// What the reader's question "may I go on reading for the audio?" found.
    enum Hold: Equatable {
        /// The clock is not held (not played yet, started, or the gate is off).
        case notHolding
        /// The clock is held and the held pictures have room: read on.
        case holding
        /// The clock is held and the pictures have no room left: this call started it.
        case opened(GateOpener)
    }

    /// What `play` did.
    enum Play: Equatable {
        /// The gate is off (`deactivate()`): nothing happened.
        case ignored
        /// The clock had started before (this is a resume after a pause): it runs again.
        case resumed
        /// The clock started by this call, and this is what let it.
        case started(GateOpener)
        /// The clock is held. The caller sets the timer for this generation.
        case holding(generation: Int)
        /// A hold is already on (a second `play()`): nothing to do.
        case stillHolding
    }

    /// What `seekEnded` did.
    enum SeekEnd: Equatable {
        /// The gate is off (`deactivate()`): nothing happened.
        case ignored
        /// The host's last word is a pause (or the pipeline is not in a state a clock
        /// runs in): the clock stays where the seek parked it.
        case stayedStopped
        /// The host's last word is play, and the clock is held: the sound, the limit
        /// or the cap starts it, as they would have without the seek.
        case stillHolding
        /// The host's last word is play, and the clock had started: it runs again.
        case resumed
    }

    private enum Phase { case idle, holding, started }

    private let lock = NSLock()
    private let margin: CMTime
    private var phase = Phase.idle
    /// Counts the holds, so a timer that was set for an earlier one (a `pause()`
    /// ended it, a `play()` began another) finds that it is not its own.
    private var generation = 0
    private var hasVideo = false
    private var hasAudio = false
    /// The presentation time the clock is parked on: the first picture's. `nil`
    /// until the first picture has anchored it.
    private var anchor: CMTime?
    private var decodedAudioEnd = CMTime.invalid
    /// The hold's time limit ran out while there was no anchor to start the clock
    /// on: the first picture starts it (`anchored`). Per hold.
    private var limitRanOut = false
    private var inactive = false
    private var acquisitionCount = 0

    init(tuning: LiveTuning.Gate) {
        margin = CMTime(value: CMTimeValue(tuning.marginMilliseconds), timescale: 1000)
    }

    /// For tests: how often a lock was taken, and by whom it had to be: a film's
    /// pipeline has no gate at all, a live one's is asked by every pass of the
    /// feed loop that has to know whether the clock is held.
    var acquisitions: Int { lock.withLock { acquisitionCount } }

    /// For tests: whether a hold is on, and what the gate decides on.
    var snapshot: (isHolding: Bool, anchor: CMTime?, decodedAudioEnd: CMTime) {
        lock.withLock { (phase == .holding, anchor, decodedAudioEnd) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        acquisitionCount += 1
        return body()
    }

    // MARK: - Facts from the feed queue

    /// Which tracks the source has decoders for. Only a source with both has
    /// anything to wait for.
    func configure(video: Bool, audio: Bool) {
        locked {
            hasVideo = video
            hasAudio = audio
        }
    }

    /// The clock was parked on the first picture. When the hold is waiting for
    /// exactly this — the sound already covers the picture, or the hold's limit
    /// ran out before there was a picture — this call starts the clock **at
    /// `time`** and says what let it.
    func anchored(at time: CMTime, start: () -> Void) -> GateOpener? {
        locked {
            anchor = time
            guard !inactive, phase == .holding else { return nil }
            let opener: GateOpener
            if audioCoversTheFirstPicture {
                opener = .audio
            } else if limitRanOut {
                opener = .timer
            } else {
                return nil
            }
            phase = .started
            start()
            return opener
        }
    }

    /// Decoded audio up to `end` is in hand. When that is what the hold waits
    /// for, this call starts the clock and says so.
    func decodedAudio(end: CMTime, start: () -> Void) -> GateOpener? {
        locked {
            if !decodedAudioEnd.isValid || end > decodedAudioEnd { decodedAudioEnd = end }
            guard !inactive, phase == .holding, audioCoversTheFirstPicture else { return nil }
            phase = .started
            start()
            return .audio
        }
    }

    /// The reader, about to read: is the clock held, and is there room to hold
    /// more? With no room the clock starts here and now.
    func hold(roomLeft: Bool, start: () -> Void) -> Hold {
        locked {
            guard !inactive, phase == .holding else { return .notHolding }
            guard !roomLeft else { return .holding }
            phase = .started
            start()
            return .opened(.holdCap)
        }
    }

    /// A seek has ended: the renderers were flushed and refilled (a renderer
    /// recovery), or the source refused the seek, and the clock stands where the
    /// seek parked it.
    ///
    /// What the seek found when it began is not what decides whether the clock
    /// runs again: the host's `play()` and `pause()` of a live source do not wait
    /// for the feed queue the seek runs on, so one can have come while the seek
    /// was working, and the host's **last** word is the one that counts.
    /// `playing` says whether it is play (it is asked under this lock, which every
    /// `play`, `pause` and opener takes, so the answer cannot change under the
    /// decision), and this call starts the clock with `start` when it is play and
    /// the clock is not held. A clock that is held is the hold's to start.
    func seekEnded(playing: () -> Bool, start: () -> Void) -> SeekEnd {
        locked {
            guard !inactive else { return .ignored }
            guard playing() else { return .stayedStopped }
            switch phase {
            case .started:
                start()
                return .resumed
            case .holding:
                return .stillHolding
            case .idle:
                // Not reachable: the state is `.playing` only after a `play()`, and
                // a `play()` moves the phase on (and a `pause()` that ends a hold
                // moves the state to `.paused` in the same breath).
                return .stayedStopped
            }
        }
    }

    // MARK: - From the host's thread

    /// `play()`. `start` receives the anchor (`nil` before the first picture has
    /// anchored the clock) and starts the clock — when this call is what starts
    /// it. `accepted` runs for every outcome but `.ignored`, after the decision
    /// and under the same lock: it is where the pipeline's state becomes
    /// `.playing`, in the same breath as the clock.
    func play(start: (CMTime?) -> Void, accepted: () -> Void) -> Play {
        locked {
            guard !inactive else { return .ignored }
            let outcome: Play
            switch phase {
            case .started:
                start(anchor)
                outcome = .resumed
            case .holding:
                outcome = .stillHolding
            case .idle:
                if !(hasVideo && hasAudio) {
                    // One track: nothing to wait for. (This is the only place the clock
                    // starts without an anchor, and it is for a source that has no
                    // picture to anchor it, or no sound to wait for.)
                    phase = .started
                    start(anchor)
                    outcome = .started(.noGate)
                } else if audioCoversTheFirstPicture {
                    // Both tracks, and the sound already covers the first picture.
                    phase = .started
                    start(anchor)
                    outcome = .started(.audio)
                } else {
                    // Both tracks, and anything else holds the clock — also when there
                    // is no picture yet: the clock has nothing to start on (see the
                    // type's note).
                    phase = .holding
                    limitRanOut = false
                    generation += 1
                    outcome = .holding(generation: generation)
                }
            }
            accepted()
            return outcome
        }
    }

    /// `pause()`: a hold that is on ends (a later `play()` decides afresh), and
    /// `apply` runs with the lock held, so it cannot fall between an opener's
    /// decision and the opener's start. It stops the clock, and it is where the
    /// pipeline's state becomes `.paused`.
    func pause(apply: () -> Void) {
        locked {
            if phase == .holding {
                phase = .idle
                limitRanOut = false
            }
            apply()
        }
    }

    /// The gate's timer, for the hold of `generation`. With no picture yet there
    /// is nothing to start the clock on: the limit is remembered, the hold goes
    /// on, and the first picture starts the clock (`anchored`).
    func timerFired(generation fired: Int, start: () -> Void) -> GateOpener? {
        locked {
            guard !inactive, phase == .holding, generation == fired else { return nil }
            guard anchor != nil else {
                limitRanOut = true
                return nil
            }
            phase = .started
            start()
            return .timer
        }
    }

    /// `stop()` or a failure: nothing may start the clock any more. This does not
    /// open the gate: no closure runs, nothing is reported as a start, and every
    /// call after it finds the gate off.
    func deactivate() {
        locked { inactive = true }
    }

    // MARK: -

    private var audioCoversTheFirstPicture: Bool {
        guard let anchor, decodedAudioEnd.isValid else { return false }
        return decodedAudioEnd >= anchor + margin
    }
}
