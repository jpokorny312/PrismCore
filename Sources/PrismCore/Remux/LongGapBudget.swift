import Foundation
#if os(iOS) || os(tvOS) || os(visionOS)
import os
#endif

/// The memory the long-GOP exception may cost: a gap over `SegmentPlan.maxTrustedGapSeconds` is planned only when the
/// segment it makes is estimated to fit in a share of what the process may still allocate.
///
/// `FMP4SegmentWriter` holds a segment in memory while it is cut, so a 134 s GOP at 60 Mbit/s is one segment of about
/// 1 GB (1.9 GB resident at the peak on the Mac). Planned, a jump into the closing credits lands on that segment at once,
/// at whatever moment it is made and with whatever else the process holds, and on an Apple TV that is a way to be killed.
/// So the exception is granted only when the segment is estimated at no more than `maxShareOfAvailableMemory` of
/// `os_proc_available_memory()`; refused, `SegmentPlan.keyframePlan` answers as it did before the exception existed
/// (`nil`) and the film plays in order, the shape every source with such a gap had until then.
///
/// That is all the budget decides: whether the film is planned, and with it whether a jump lands on the long GOP at once.
/// It does not decide what `FMP4SegmentWriter` holds. Played in order, the producer cuts the same segments (`HLSRemuxer`
/// drops the `.uniform` plan and cuts at the first keyframe after `pts + boundaryStep`), so the 134 s GOP is one segment
/// there too and is held in the same way once production reaches it: the peak does not drop, it only no longer comes
/// with a jump.
///
/// The three inputs are closures, read only when `allows` is asked. `keyframePlan` asks only for an index that needs the
/// exception and has passed every other condition of it, so a film with no gap over the cap reads neither the memory nor
/// the source's size, and says nothing: for it nothing differs from before the budget existed. They are closures also so
/// a test can feed them and count the reads, with no global state to reset.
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
    /// Where each check says what it decided, one line per check (`PrismCoreLog`). Never carries a title, an address or a
    /// path: only seconds and MiB.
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

    /// What the device says it can still allocate: `os_proc_available_memory()` on an iPhone, iPad, Apple TV or Apple
    /// Vision Pro. `nil` - no limit - on the Mac, which has no such call, and for an iPhone or iPad app running on a Mac
    /// (`isiOSAppOnMac`) and for Mac Catalyst, where the call runs but nothing says what its figure means against a
    /// Mac's memory. The exception is granted there as it always was: a 0 would be "never planned", a step back from
    /// the exception itself exactly where 1.9 GB resident was measured and borne.
    ///
    /// The decision is `deviceFigure`, which compiles everywhere; this only says which side of it the build is on.
    static let deviceAvailableBytes: () -> Int64? = {
        #if os(iOS) || os(tvOS) || os(visionOS)
        #if targetEnvironment(macCatalyst)
        let isOnMac = true
        #else
        let isOnMac = ProcessInfo.processInfo.isiOSAppOnMac
        #endif
        return LongGapBudget.deviceFigure(isOnMac: isOnMac, osProcAvailable: { Int64(os_proc_available_memory()) })
        #else
        // macOS: no `os_proc_available_memory()` to ask.
        return nil
        #endif
    }

    /// What `deviceAvailableBytes` answers, as a pure function in code that compiles on every platform, so a test can
    /// reach both sides without a device. On a Mac (`isOnMac`: macOS itself, an iOS app running on a Mac, Mac Catalyst)
    /// there is no figure and the OS is not asked; anywhere else it is what `osProcAvailable` says.
    ///
    /// Apple's header: 0 is returned for a process that is not an app and for one over its memory limit. 0 is a figure
    /// like any other here: a budget of nothing, no gap is granted and the film plays in order, as it did before the
    /// exception.
    static func deviceFigure(isOnMac: Bool, osProcAvailable: () -> Int64) -> Int64? {
        isOnMac ? nil : osProcAvailable()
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
    /// estimate, an average, does not try to resolve. `true` with no figure for the memory; `false` when the estimated
    /// size is over the budget or cannot be estimated at all.
    ///
    /// Each check says its verdict once through `notice`, granted or refused: the longest gap, the estimated segment, the
    /// budget and the memory available, in whole seconds and MiB. The figure of `os_proc_available_memory()` is thus on
    /// record also for a film that is planned, which is what a test on a device wants. With no figure for the memory (the
    /// Mac) there is nothing to estimate against and the source is not asked, so that line carries the gap alone.
    func allows(segmentSeconds: Double) -> Bool {
        let gap = "longest gap \(Self.whole(segmentSeconds)) s"
        guard let available = availableBytes() else {
            notice("long GOP planned, no memory limit on this platform: \(gap)")
            return true
        }
        let budget = Self.budgetBytes(availableBytes: available)
        let availableMiB = "available \(Self.mebibytes(Double(available))) MiB"
        guard let rate = bytesPerSecond() else {
            notice(
                "long GOP not planned, the film plays in order: \(gap), "
                + "its segment cannot be estimated (the source's size and bit rate are unknown), "
                + "budget \(Self.mebibytes(Double(budget))) MiB, \(availableMiB)"
            )
            return false
        }
        let estimated = segmentSeconds * rate
        guard estimated <= Double(budget) else {
            notice(
                "long GOP not planned, the film plays in order: \(gap), "
                + "its segment is estimated at \(Self.mebibytes(estimated)) MiB, "
                + "over the budget of \(Self.mebibytes(Double(budget))) MiB, \(availableMiB)"
            )
            return false
        }
        notice(
            "long GOP planned: \(gap), its segment is estimated at \(Self.mebibytes(estimated)) MiB, "
            + "within the budget of \(Self.mebibytes(Double(budget))) MiB, \(availableMiB)"
        )
        return true
    }

    private static func mebibytes(_ bytes: Double) -> Int { whole(bytes / 1_048_576) }

    /// A log figure that cannot trap whatever the source claims.
    private static func whole(_ value: Double) -> Int {
        guard value.isFinite else { return Int.max }
        return Int(min(max(value.rounded(), 0), 9_007_199_254_740_992))
    }
}
