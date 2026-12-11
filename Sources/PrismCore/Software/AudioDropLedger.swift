import Foundation

/// The bookkeeping for the audio packets a live pipeline throws away **after its
/// join**: how many it may lose before a few bad packets are a broken stream, and
/// when the host is told.
///
/// A live channel now and then carries an audio packet nobody can decode (damaged on
/// the way: a device log shows `[ac3]` errors and then the decoder's code -16976906).
/// Ending the whole session for
/// it - which is what an error after the join did - costs the viewer the picture
/// too. So the pipeline throws that one packet away and plays on. This type is the
/// bound on that: **at most `limit` (64) packets within any `windowNanoseconds`
/// (10 s)**, and the packet after them is not thrown away but ends the stream with the
/// error the decoder gave, exactly as it always did. A stream that keeps losing
/// packets is not having a glitch.
///
/// The window slides: it is the last 64 discards and the time since the oldest of them,
/// not a block of ten seconds that starts over at a fixed moment (a block would let 128
/// through across its edge). The oldest of the last 64 is *outside* the window once it
/// is `windowNanoseconds` old or older.
///
/// It also says **when to tell the host** (`Verdict.discard(say:)`): the first discard
/// always, then at most one in `lineIntervalNanoseconds`. The count is `total`.
///
/// Pure: the time comes in as an argument (`SoftwarePlaybackPipeline.Timing.now`, a
/// monotonic clock in nanoseconds), nothing is read from the world, and a test drives it
/// with numbers.
struct AudioDropLedger: Equatable {

    /// The most packets that may be thrown away within `windowNanoseconds`.
    static let limit = 64
    /// The span `limit` is counted in.
    static let windowNanoseconds: UInt64 = 10_000_000_000
    /// The least time between two lines told to the host.
    static let lineIntervalNanoseconds: UInt64 = 10_000_000_000

    enum Verdict: Equatable {
        /// Throw the packet away. `say`: this discard is told to the host.
        case discard(say: Bool)
        /// The budget is spent: this packet is not thrown away, the stream ends.
        case giveUp
    }

    /// Packets thrown away so far - the ones the budget let through.
    private(set) var total = 0

    /// The moments of the last (up to) `limit` discards, as a ring: once it is full, `oldest`
    /// is where the oldest of them sits and the next discard takes its place.
    private var moments: [UInt64] = []
    private var oldest = 0
    /// When the host was last told (the line's ten seconds are counted from it).
    private var lastLine: UInt64?

    /// One packet could not be decoded, at `now`: what to do with it. A packet that is
    /// refused (`giveUp`) is not recorded: the ledger is as it was.
    mutating func record(at now: UInt64) -> Verdict {
        if moments.count == Self.limit {
            // The 65th within the window is the one against the oldest of the last 64. A clock that
            // went backwards (it must not: it is a monotonic one) counts as no time having passed.
            let age = now >= moments[oldest] ? now - moments[oldest] : 0
            guard age >= Self.windowNanoseconds else { return .giveUp }
            moments[oldest] = now
            oldest = (oldest + 1) % Self.limit
        } else {
            moments.append(now)
        }
        total += 1
        var say = true
        if let lastLine {
            say = now >= lastLine && now - lastLine >= Self.lineIntervalNanoseconds
        }
        if say { lastLine = now }
        return .discard(say: say)
    }
}
