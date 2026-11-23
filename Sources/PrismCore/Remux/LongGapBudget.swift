import Foundation
#if os(iOS) || os(tvOS) || os(visionOS)
import os
#endif

/// The memory the long-GOP exception may cost: a gap over `SegmentPlan.maxTrustedGapSeconds` is planned only when the
/// segment it makes fits in a share of what the process may still allocate.
///
/// `FMP4SegmentWriter` holds a segment in memory while it is cut, so a 134 s GOP at 60 Mbit/s is one segment of about
/// 1 GB (1.9 GB resident at the peak on the Mac), and a jump into the closing credits lands on it at once. On an Apple TV
/// that is a way to be killed. So the exception is granted only when the segment is estimated at no more than
/// `maxShareOfAvailableMemory` of `os_proc_available_memory()`; refused, `SegmentPlan.keyframePlan` answers as it did
/// before the exception existed (`nil`) and the film plays in order, the shape every source with such a gap had until then.
///
/// The three inputs are closures, read only when `allows` is asked. `keyframePlan` asks only for an index that needs the
/// exception and has passed every other condition of it, so a film with no gap over the cap reads neither the memory nor
/// the source's size: for it nothing differs from before the budget existed. They are closures also so a test can feed
/// them and count the reads, with no global state to reset.
struct LongGapBudget {

    /// One segment may take at most this share of the memory the process may still allocate - a share and not all of it,
    /// because the snapshot is taken when the film is planned, before the player, its decoders and the other segments
    /// have taken theirs. A named constant: it is retuned here and nowhere else.
    static let maxShareOfAvailableMemory = 0.25

    /// The source's average bytes per second, or `nil` when neither its size nor its bit rate is known
    /// (`estimateBytesPerSecond`).
    let bytesPerSecond: () -> Double?
    /// The bytes the process may still allocate. `nil` is "no such figure on this platform" and means no limit.
    let availableBytes: () -> Int64?
    /// Where a refusal is said (`PrismCoreLog`). Never carries a title, an address or a path.
    let notice: (String) -> Void

    init(
        bytesPerSecond: @escaping () -> Double?,
        availableBytes: @escaping () -> Int64? = LongGapBudget.deviceAvailableBytes,
        notice: @escaping (String) -> Void = { PrismCoreLog.notice($0) }
    ) {
        self.bytesPerSecond = bytesPerSecond
        self.availableBytes = availableBytes
        self.notice = notice
    }

    /// What the device says it can still allocate: `os_proc_available_memory()` on iOS, tvOS and visionOS. `nil` on the
    /// Mac, which has no such call and, for this purpose, no limit - the exception is granted there as it always was.
    ///
    /// Apple's header: 0 is returned for a process that is not an app and for one over its memory limit. 0 is a figure
    /// like any other here: a budget of nothing, no gap is granted and the film plays in order, the safe side.
    static let deviceAvailableBytes: () -> Int64? = {
        #if os(iOS) || os(tvOS) || os(visionOS)
        return Int64(os_proc_available_memory())
        #else
        return nil
        #endif
    }

    /// The bytes one segment may take when the process may still allocate `availableBytes`.
    static func budgetBytes(availableBytes: Int64) -> Int64 {
        let share = (Double(max(availableBytes, 0)) * maxShareOfAvailableMemory).rounded(.down)
        // A share retuned past 1 must not trap in the conversion.
        return share >= Double(Int64.max) ? Int64.max : Int64(share)
    }

    /// The source's average bytes per second: its size over its duration, else the container's bit rate over eight.
    /// The size is what the transport answered (HTTP, file or host input alike). The bit rate is libavformat's own figure
    /// - on the repo's fixtures it is derived from that same size and duration - so it adds nothing where the size is
    /// known and only stands in where it is not (a host input with no length). A negative `sourceBytes` is `avio_size`'s
    /// error. With neither, `nil`, and `allows` then refuses: a guess would grant the one thing this exists to refuse.
    static func estimateBytesPerSecond(sourceBytes: Int64, durationSeconds: Double, bitRate: Int64) -> Double? {
        if sourceBytes > 0, durationSeconds.isFinite, durationSeconds > 0 {
            return Double(sourceBytes) / durationSeconds
        }
        return bitRate > 0 ? Double(bitRate) / 8 : nil
    }

    /// Whether a segment of `segmentSeconds` may be held in memory. The caller passes the longest gap over the cap; the
    /// cut itself can run up to one target longer (137.5 s for the real file's 134 s gap), a few per cent that this
    /// estimate, an average, does not try to resolve. `true` with no figure for the memory; `false`, and a notice, when
    /// the estimated size is over the budget or cannot be estimated at all.
    func allows(segmentSeconds: Double) -> Bool {
        guard let available = availableBytes() else { return true }
        let budget = Self.budgetBytes(availableBytes: available)
        guard let rate = bytesPerSecond() else {
            notice(
                "long GOP not planned, the film plays in order: longest gap \(Self.whole(segmentSeconds)) s, "
                + "its segment cannot be estimated (the source's size and bit rate are unknown), "
                + "budget \(Self.mebibytes(Double(budget))) MiB"
            )
            return false
        }
        let estimated = segmentSeconds * rate
        guard estimated <= Double(budget) else {
            notice(
                "long GOP not planned, the film plays in order: longest gap \(Self.whole(segmentSeconds)) s, "
                + "its segment is estimated at \(Self.mebibytes(estimated)) MiB, "
                + "over the budget of \(Self.mebibytes(Double(budget))) MiB"
            )
            return false
        }
        return true
    }

    private static func mebibytes(_ bytes: Double) -> Int { whole(bytes / 1_048_576) }

    /// A log figure that cannot trap whatever the source claims.
    private static func whole(_ value: Double) -> Int {
        guard value.isFinite else { return Int.max }
        return Int(min(max(value.rounded(), 0), 9_007_199_254_740_992))
    }
}
