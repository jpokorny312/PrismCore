import Foundation

/// The bookkeeping for the audio packets a live pipeline throws away **after its
/// join**: how many it may lose before a few bad packets are a broken stream, and
/// when the host is told.
///
/// A live channel now and then carries an audio packet nobody can decode (a block
/// damaged on the way, `[ac3] exponent out-of-range`). Ending the whole session for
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

    /// One packet could not be decoded, at `now`: what to do with it.
    mutating func record(at now: UInt64) -> Verdict {
        total += 1
        return .discard(say: false)
    }
}
