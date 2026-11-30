import Foundation

/// The arithmetic of a live start's time budget (`LiveTuning.startBudgetMilliseconds`),
/// on the monotonic clock in nanoseconds (`DispatchTime.now().uptimeNanoseconds`),
/// kept apart from the pipeline so that the **order** of the things that must end
/// before the host's own limit is a calculation a test can make with numbers.
///
/// The host (the app) gives up on a start that has shown no picture after its own
/// limit - 6 s, counted from before the probe, which has taken 2 to 2.5 s of it by the
/// time the pipeline loads. Two things inside the pipeline can only end in a **named
/// failure** if they end before that limit does; otherwise the host's collective
/// timeout fires first and the log says nothing of the cause:
///
/// - the wait for a keyframe that carries the parameter sets (`parameterSetWaitEnd`);
/// - the one retry of VideoToolbox after it failed on the first picture
///   (`allowsHardwareRetry`).
///
/// Both stop at the **deadline**: the budget counted from the load's start, less a
/// second kept back for the host to act on the failure (to open its fallback).
struct LiveStartBudget: Equatable, Sendable {

    /// When the host began the load, on the clock named above.
    let loadStart: UInt64
    /// The host's whole budget in milliseconds; `0` is none (a film, and every host
    /// that does not set it).
    let budgetMilliseconds: Int

    /// What the deadline keeps back from the budget: the time the host needs, after a
    /// failure, to do something about it.
    static let reserveNanoseconds: UInt64 = 1_000_000_000
    /// How much time a retry of VideoToolbox needs before the deadline to be worth
    /// starting: the join has to find the next keyframe (up to a GOP of 0.5 to 2 s) and
    /// the picture has to come out of it.
    static let retryNeedsNanoseconds: UInt64 = 1_500_000_000

    /// No budget: nothing is bounded by it.
    static let none = LiveStartBudget(loadStart: 0, budgetMilliseconds: 0)

    /// `loadStart + budget - 1000 ms` - and `loadStart` itself for a budget of a second or
    /// less, which has no room to keep anything back - or `nil` for no budget.
    var deadline: UInt64? {
        guard budgetMilliseconds > 0 else { return nil }
        let budget = UInt64(budgetMilliseconds) &* 1_000_000
        return loadStart &+ (budget > Self.reserveNanoseconds ? budget - Self.reserveNanoseconds : 0)
    }

    /// When the wait for parameter sets ends: `waitMilliseconds` after the first video
    /// packet, or at the deadline if that comes first. (A wait of zero or less is no
    /// wait: it ends at the first packet.)
    static func parameterSetWaitEnd(
        firstVideoPacketAt first: UInt64, waitMilliseconds: Int, deadline: UInt64?
    ) -> UInt64 {
        let wait = first &+ UInt64(max(0, waitMilliseconds)) &* 1_000_000
        guard let deadline else { return wait }
        return min(wait, deadline)
    }

    /// Whether a retry of VideoToolbox that begins at `now` can still end before the
    /// deadline with room to spare (`retryNeedsNanoseconds`). Always, when there is no
    /// deadline: nothing bounds a start that has no budget.
    static func allowsHardwareRetry(at now: UInt64, deadline: UInt64?) -> Bool {
        guard let deadline else { return true }
        return now &+ retryNeedsNanoseconds < deadline
    }
}
