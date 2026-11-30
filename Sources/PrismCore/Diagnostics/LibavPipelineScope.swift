import Foundation

/// What one **live** pipeline has of the process's libav tap (`LibavLogTap`): its
/// registration (while it is registered the tap keeps what libav says), its window
/// (the first ten seconds of the start, when libav's level is `VERBOSE`), and how
/// much of what the ring holds it has told its host.
///
/// **What the host gets.** At most `maxEvents` `LiveEvent.libavMessage` per
/// pipeline, the first ones: a start's first lines are what explains it, and a
/// stream that is wrong says the same thing a thousand times. A line identical to
/// the one before it (the same level, the same text) is not told again; the run it
/// ends is told once, behind it, as `previous line repeated N more times` - so the
/// first line of a run is never held back, and a count costs one event of the
/// twelve, not a hundred.
///
/// **Threads.** Feed-queue state, like everything else the pipeline reads and
/// writes while it works: `begin` runs inside `load` (on the feed queue), `forward`
/// at the top of every packet read (the feed queue), `end` in `teardown()` and
/// `fail(_:)` (the feed queue; `deinit` for a pipeline nobody stopped). The state
/// is under a lock of its own all the same, so that a reader on another thread (a
/// test) sees one thing and not half of it, and no path takes the tap's lock
/// before this one's: the order is always scope, then tap. Nothing here is called
/// from inside libav's callback, and the host's closure is never called under
/// either lock (the pipeline's extension calls it with what these return).
final class LibavPipelineScope: @unchecked Sendable {

    /// The most `libavMessage` events one pipeline sends: the lines and the counts.
    static let maxEvents = 12
    /// How long after `begin` the level stays at `VERBOSE`.
    static let windowNanoseconds: UInt64 = 10_000_000_000

    /// What a scope knows about itself, for tests.
    struct State: Equatable {
        var began = false
        var windowOpen = false
        var ended = false
        /// Events handed out so far.
        var emitted = 0
        /// Lines (and counts) left out because `maxEvents` was reached.
        var suppressed = 0
    }

    private let tap: LibavLogTap
    private let lock = NSLock()
    private var state = State()
    private var now: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    private var startedAt: UInt64 = 0
    /// The last line that came in (told or not), and how many identical ones have come
    /// behind it since it was told.
    private var previous: LibavLogLine?
    private var repeats = 0
    private var scratch: [LibavLogLine] = []

    /// - Parameter tap: the process's, unless a test gives its own.
    init(tap: LibavLogTap = .shared) {
        self.tap = tap
        scratch.reserveCapacity(LibavLogTap.ringCapacity)
    }

    var snapshot: State { lock.withLock { state } }

    /// A live start begins: libav's level goes to `VERBOSE` (with whoever else is in
    /// their first seconds) and the tap starts keeping lines. `clock` is the
    /// monotonic clock the ten seconds are counted on (`Timing.now`).
    func begin(now clock: @escaping @Sendable () -> UInt64) {
        lock.withLock {
            guard !state.began else { return }
            state.began = true
            state.windowOpen = true
            now = clock
            startedAt = clock()
            tap.ensureInstalled()
            tap.scopeBegan()
        }
    }

    /// The feed loop is at a packet: close the window if its ten seconds are over
    /// (the level goes back to `WARNING` unless another start is still in its own),
    /// and hand over what libav has said since the last time.
    func forward() -> [LiveEvent] {
        lock.withLock {
            guard state.began, !state.ended else { return [] }
            closeWindowIfDue()
            tap.drain(into: &scratch)
            return collapse(scratch)
        }
    }

    /// The pipeline is torn down or has failed: the last of what libav said (the
    /// reason, for a failure) is handed over, the window closes if it is still open,
    /// and the tap stops keeping lines for this pipeline. **Once**: a second call
    /// (a failure and then the teardown) hands over nothing and changes nothing.
    func end() -> [LiveEvent] {
        lock.withLock {
            guard state.began, !state.ended else { return [] }
            state.ended = true
            tap.drain(into: &scratch)
            var events = collapse(scratch)
            flushRepeats(into: &events)
            let windowWasOpen = state.windowOpen
            state.windowOpen = false
            tap.scopeEnded(windowWasOpen: windowWasOpen)
            return events
        }
    }

    // MARK: - Under `lock`

    private func closeWindowIfDue() {
        guard state.windowOpen else { return }
        let current = now()
        guard current >= startedAt, current - startedAt >= Self.windowNanoseconds else { return }
        state.windowOpen = false
        tap.windowClosed()
    }

    /// The events for `lines`, oldest first: a line that is the same as the one
    /// before it is counted, not told.
    private func collapse(_ lines: [LibavLogLine]) -> [LiveEvent] {
        var events: [LiveEvent] = []
        for line in lines {
            if line == previous {
                repeats += 1
                continue
            }
            flushRepeats(into: &events)
            previous = line
            offer(line, into: &events)
        }
        return events
    }

    /// Tell the run of repeats that ended, if there was one.
    private func flushRepeats(into events: inout [LiveEvent]) {
        guard repeats > 0, let previous else { return }
        let count = repeats
        repeats = 0
        offer(LibavLogLine(level: previous.level, text: Self.repeatText(count)), into: &events)
    }

    private func offer(_ line: LibavLogLine, into events: inout [LiveEvent]) {
        guard state.emitted < Self.maxEvents else {
            state.suppressed += 1
            return
        }
        state.emitted += 1
        events.append(.libavMessage(level: line.level, text: line.text))
    }

    static func repeatText(_ count: Int) -> String {
        count == 1 ? "previous line repeated 1 more time" : "previous line repeated \(count) more times"
    }
}
