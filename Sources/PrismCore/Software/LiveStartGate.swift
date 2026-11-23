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
/// - the feed queue: decoded audio arrives, and the reader asks whether to go on
///   reading while the clock is held;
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
/// the caller's to emit, *after* the call returns and the lock is gone.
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

    /// The clock was parked on the first picture.
    func anchored(at time: CMTime) {
        locked { anchor = time }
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

    // MARK: - From the host's thread

    /// `play()`. `start` receives the anchor (`nil` before the first picture has
    /// anchored the clock) and starts the clock.
    func play(start: (CMTime?) -> Void) -> Play {
        locked {
            guard !inactive else { return .ignored }
            switch phase {
            case .started:
                start(anchor)
                return .resumed
            case .holding:
                return .stillHolding
            case .idle:
                guard hasVideo, hasAudio, anchor != nil else {
                    phase = .started
                    start(anchor)
                    return .started(.noGate)
                }
                if audioCoversTheFirstPicture {
                    phase = .started
                    start(anchor)
                    return .started(.audio)
                }
                phase = .holding
                generation += 1
                return .holding(generation: generation)
            }
        }
    }

    /// `pause()`: a hold that is on ends (a later `play()` decides afresh), and
    /// `stopClock` runs with the lock held, so it cannot fall between an opener's
    /// decision and the opener's start.
    func pause(stopClock: () -> Void) {
        locked {
            if phase == .holding { phase = .idle }
            stopClock()
        }
    }

    /// The gate's timer, for the hold of `generation`.
    func timerFired(generation fired: Int, start: () -> Void) -> GateOpener? {
        locked {
            guard !inactive, phase == .holding, generation == fired else { return nil }
            phase = .started
            start()
            return .timer
        }
    }

    /// `stop()` or a failure: nothing may start the clock any more.
    func deactivate() {
        locked { inactive = true }
    }

    // MARK: -

    private var audioCoversTheFirstPicture: Bool {
        guard let anchor, decodedAudioEnd.isValid else { return false }
        return decodedAudioEnd >= anchor + margin
    }
}
