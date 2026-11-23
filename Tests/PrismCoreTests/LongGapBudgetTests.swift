import Testing
import Foundation
@testable import PrismCore
import Libavformat
import Libavutil

/// The memory ceiling of the long-GOP exception (`LongGapBudget`): a gap over the cap is planned only when the segment it
/// makes is estimated under a share of the memory the process may still allocate. `SegmentPlanTests` pins the exception
/// itself - five tests that run without a budget and stay as they were; these pin what holds it back. Every refusal here
/// is paired, in the same test, with the same arrangement in which the index IS planned: a refusal proves nothing
/// unless the same index and the same call are shown to pass.
@Suite("Long-GOP budget")
struct LongGapBudgetTests {

    // 1 ms ticks, as in `SegmentPlanTests`: 1000 ticks = 1 s.
    private let tick = 0.001

    // MARK: - Fixtures

    /// The real file of 2026-11-06 (a UHD HDR10 MOV of 88 minutes, median gap 0.7 s, two long GOPs in the closing credits),
    /// scaled to 30 minutes - the index `SegmentPlanTests` uses. Its longest gap is 130 s, the other 128 s.
    private func filmWithTwoLongGOPsAtTheEnd() -> [Int64] {
        var keyframes: [Int64] = stride(from: 0, through: 1_200_000, by: 2_000).map(Int64.init)
        keyframes += [1_330_000, 1_458_000]
        keyframes += stride(from: 1_460_000, through: 1_798_000, by: 2_000).map(Int64.init)
        return keyframes
    }

    /// A film of 30 minutes with a keyframe every 2 s and one gap of `gapSeconds` after the twentieth minute.
    private func filmWithOneLongGOP(gapSeconds: Int64) -> [Int64] {
        var keyframes: [Int64] = stride(from: 0, through: 1_200_000, by: 2_000).map(Int64.init)
        keyframes += Array(stride(from: 1_200_000 + gapSeconds * 1_000, through: Int64(1_798_000), by: 2_000))
        return keyframes
    }

    /// A film of 30 minutes with a keyframe every 2 s: no gap over the cap at all.
    private func ordinaryFilm() -> [Int64] {
        stride(from: 0, through: 1_798_000, by: 2_000).map(Int64.init)
    }

    /// What a budget was asked and what it said, so a test can see WHAT was read and WHEN, with no global state.
    private final class Reads {
        var memory = 0
        var source = 0
        var notices: [String] = []
    }

    private func budget(_ reads: Reads = Reads(), rate: Double?, available: Int64?) -> LongGapBudget {
        LongGapBudget(
            bytesPerSecond: { reads.source += 1; return rate },
            availableBytes: { reads.memory += 1; return available },
            notice: { reads.notices.append($0) }
        )
    }

    private func plan(_ keyframes: [Int64], _ budget: LongGapBudget?, reachesTheEnd: Bool = true) -> [SegmentPlan.Entry]? {
        SegmentPlan.keyframePlan(
            keyframes: keyframes, durationSeconds: 1_800, tickSeconds: tick, targetSeconds: 6,
            indexReachesTheEnd: reachesTheEnd, longGapBudget: budget
        )
    }

    private func mebibytes(_ bytes: Double) -> Int { Int((bytes / 1_048_576).rounded()) }

    // MARK: - The decision

    @Test("1: long GOPs whose segment fits the budget are planned, exactly as without a budget")
    func aSegmentUnderTheBudgetIsPlanned() throws {
        let film = filmWithTwoLongGOPsAtTheEnd()
        let reads = Reads()
        // 130 s at 1 MB/s (8 Mbit/s) = 130 MB, against a quarter of 4 GiB.
        let entries = try #require(plan(film, budget(reads, rate: 1_000_000, available: 4 << 30)))
        #expect(entries == plan(film, nil))
        #expect(entries.map(\.duration).max() == 130)
        // The grant is said too, once (what it says is pinned by test 9).
        #expect(reads.notices.count == 1)
    }

    @Test("2: the same index with a segment over the budget is not planned - the film plays in order")
    func aSegmentOverTheBudgetIsNotPlanned() throws {
        let film = filmWithTwoLongGOPsAtTheEnd()
        // 130 s at 7.5 MB/s (60 Mbit/s) = 975 MB, against a quarter of 2 GiB.
        #expect(plan(film, budget(rate: 7_500_000, available: 2 << 30)) == nil)
        // The counter-proof, same index and same call: planned without a budget, and with room for the segment.
        #expect(plan(film, nil) != nil)
        #expect(plan(film, budget(rate: 7_500_000, available: 8 << 30)) != nil)
    }

    @Test("3: the boundary is the budget itself - exactly it is planned, one byte more is not")
    func theBoundaryIsTheBudget() {
        // A gap of 128 s, a power of two, so that rate * gap is exact in floating point and "one byte" is one byte.
        let film = filmWithOneLongGOP(gapSeconds: 128)
        let available: Int64 = 1 << 30
        let budgetBytes = LongGapBudget.budgetBytes(availableBytes: available)
        #expect(budgetBytes > 0)
        #expect(plan(film, budget(rate: Double(budgetBytes) / 128, available: available)) != nil)
        #expect(plan(film, budget(rate: Double(budgetBytes + 1) / 128, available: available)) == nil)
    }

    @Test("4: a budget and no estimate - the source's size and bit rate unknown - the exception is not granted")
    func aBudgetWithoutAnEstimateIsNotPlanned() {
        let film = filmWithTwoLongGOPsAtTheEnd()
        let reads = Reads()
        #expect(plan(film, budget(reads, rate: nil, available: 8 << 30)) == nil)
        #expect(reads.source == 1, "the refusal came from somewhere else than the missing estimate")
        // The counter-proof: the same budget with a small estimate grants it, and with no figure for the memory at
        // all (the Mac) a missing estimate does not matter.
        #expect(plan(film, budget(rate: 1_000_000, available: 8 << 30)) != nil)
        #expect(plan(film, budget(rate: nil, available: nil)) != nil)
    }

    @Test("5: no figure for the memory (the Mac), or no budget at all - planned as before the budget existed")
    func noBudgetPlansAsBefore() throws {
        let film = filmWithTwoLongGOPsAtTheEnd()
        let reads = Reads()
        // A segment of 975 MB, which a budget would refuse: with no figure for the memory there is nothing to hold it to.
        let withoutFigure = try #require(plan(film, budget(reads, rate: 7_500_000, available: nil)))
        #expect(withoutFigure == plan(film, nil))
        #expect(reads.source == 0, "the Mac asks nothing of the source")
        // It says so, once, and with nothing to estimate and nothing to hold it to the line carries the gap alone.
        let line = try #require(reads.notices.first)
        #expect(reads.notices.count == 1)
        #expect(line.contains("no memory limit"), "\(line)")
        #expect(line.contains("longest gap 130 s"), "\(line)")
        #expect(!line.contains("MiB"), "a figure that was never read in \(line)")
        // The counter-proof: the same rate with a figure for the memory is refused.
        #expect(plan(film, budget(rate: 7_500_000, available: 1 << 30)) == nil)
    }

    @Test("5b: a process with nothing left (os_proc_available_memory() is 0) is granted nothing")
    func zeroAvailableGrantsNothing() {
        let film = filmWithTwoLongGOPsAtTheEnd()
        #expect(plan(film, budget(rate: 1_000_000, available: 0)) == nil)
        #expect(plan(film, budget(rate: 1_000_000, available: 4 << 30)) != nil)
    }

    @Test("6: the budget is a quarter of what may still be allocated - 1 GiB refuses the real file's 134 s at 60 Mbit/s, 8 GiB takes it")
    func theShareOfTheAvailableMemory() {
        // The one test that pins the share itself; the others take the budget from `budgetBytes`.
        #expect(LongGapBudget.maxShareOfAvailableMemory == 0.25)
        #expect(LongGapBudget.budgetBytes(availableBytes: 1 << 30) == 256 << 20)
        #expect(LongGapBudget.budgetBytes(availableBytes: 8 << 30) == 2 << 30)

        let film = filmWithOneLongGOP(gapSeconds: 134)
        let sixtyMegabit = 60_000_000.0 / 8     // 7.5 MB/s: a segment of 134 s is 1.005 GB
        #expect(plan(film, budget(rate: sixtyMegabit, available: 1 << 30)) == nil)
        #expect(plan(film, budget(rate: sixtyMegabit, available: 8 << 30)) != nil)
    }

    @Test("7: an index with no gap over the cap never reads the memory or the source, and plans as without a budget")
    func anOrdinaryFilmNeverAsksTheBudget() throws {
        let reads = Reads()
        let withBudget = try #require(plan(ordinaryFilm(), budget(reads, rate: 7_500_000, available: 1 << 20)))
        #expect(withBudget == plan(ordinaryFilm(), nil))
        #expect(reads.memory == 0 && reads.source == 0)
        #expect(reads.notices.isEmpty)
        // The counter-proof: the very same budget IS read - once each - for the film with long GOPs, and says so.
        #expect(plan(filmWithTwoLongGOPsAtTheEnd(), budget(reads, rate: 7_500_000, available: 1 << 20)) == nil)
        #expect(reads.memory == 1 && reads.source == 1)
        #expect(reads.notices.count == 1)
    }

    @Test("8: a caller without the proof, a partial map, or a gap another rule refuses stays as before - the budget is not even asked")
    func theBudgetIsAskedLast() throws {
        let film = filmWithTwoLongGOPsAtTheEnd()
        let reads = Reads()
        // A budget that would grant everything.
        let generous = budget(reads, rate: 1_000, available: 8 << 30)

        #expect(plan(film, generous, reachesTheEnd: false) == nil)
        #expect(SegmentPlan.keyframePlan(
            keyframes: film, durationSeconds: 1_800, tickSeconds: tick, targetSeconds: 6,
            coveredThroughPTS: 1_460_000, indexReachesTheEnd: true, longGapBudget: generous
        ) == nil)
        var beyondFiveMinutes: [Int64] = stride(from: 0, through: 1_000_000, by: 2_000).map(Int64.init)
        beyondFiveMinutes += stride(from: 1_350_000, through: 1_798_000, by: 2_000).map(Int64.init)    // a gap of 350 s
        #expect(plan(beyondFiveMinutes, generous) == nil)
        #expect(reads.memory == 0 && reads.source == 0 && reads.notices.isEmpty,
                "the budget was asked for an index that another rule refuses anyway")

        // The counter-proof: the same generous budget, asked of the index that passes every other rule, grants it.
        #expect(plan(film, generous) != nil)
        #expect(reads.memory == 1)
    }

    // MARK: - What is said

    @Test("9: every check is said once, granted or refused, with the longest gap, the estimate, the budget and the memory available - and nothing that names a film")
    func everyCheckIsSaidOnce() throws {
        let film = filmWithTwoLongGOPsAtTheEnd()
        let available: Int64 = 2 << 30
        let budgetMiB = mebibytes(Double(LongGapBudget.budgetBytes(availableBytes: available)))
        let availableMiB = mebibytes(Double(available))
        #expect(availableMiB == 2_048)

        // Refused, the segment over the budget.
        let refused = Reads()
        #expect(plan(film, budget(refused, rate: 7_500_000, available: available)) == nil)
        let line = try #require(refused.notices.first)
        #expect(refused.notices.count == 1)
        #expect(line.hasPrefix("long GOP not planned"), "\(line)")
        #expect(line.contains("estimated at \(mebibytes(130 * 7_500_000)) MiB"), "\(line)")
        #expect(line.contains("budget of \(budgetMiB) MiB"), "\(line)")
        #expect(line.contains("available \(availableMiB) MiB"), "\(line)")
        #expect(line.contains("longest gap 130 s"), "\(line)")
        #expect(!line.contains("/") && !line.contains("://"), "a path or an address in \(line)")

        // Refused, nothing to estimate from.
        let unknown = Reads()
        #expect(plan(film, budget(unknown, rate: nil, available: available)) == nil)
        let unknownLine = try #require(unknown.notices.first)
        #expect(unknown.notices.count == 1)
        #expect(unknownLine.hasPrefix("long GOP not planned"), "\(unknownLine)")
        #expect(unknownLine.contains("cannot be estimated"), "\(unknownLine)")
        #expect(unknownLine.contains("budget \(budgetMiB) MiB"), "\(unknownLine)")
        #expect(unknownLine.contains("available \(availableMiB) MiB"), "\(unknownLine)")
        #expect(unknownLine.contains("longest gap 130 s"), "\(unknownLine)")

        // Granted: the same four figures. This is the line the memory of a device is read off when a film IS planned.
        let granted = Reads()
        #expect(plan(film, budget(granted, rate: 1_000_000, available: available)) != nil)
        let grantLine = try #require(granted.notices.first)
        #expect(granted.notices.count == 1)
        #expect(grantLine.hasPrefix("long GOP planned"), "\(grantLine)")
        #expect(grantLine.contains("estimated at \(mebibytes(130 * 1_000_000)) MiB"), "\(grantLine)")
        #expect(grantLine.contains("budget of \(budgetMiB) MiB"), "\(grantLine)")
        #expect(grantLine.contains("available \(availableMiB) MiB"), "\(grantLine)")
        #expect(grantLine.contains("longest gap 130 s"), "\(grantLine)")
        #expect(!grantLine.contains("/") && !grantLine.contains("://"), "a path or an address in \(grantLine)")

        // One line per CHECK: the same budget asked twice says it twice; asked for a film with no gap over the cap - the
        // counter-proof, same budget, same call - it says nothing more.
        let twice = Reads()
        let shared = budget(twice, rate: 1_000_000, available: available)
        #expect(plan(film, shared) != nil)
        #expect(plan(film, shared) != nil)
        #expect(twice.notices.count == 2)
        #expect(plan(ordinaryFilm(), shared) != nil)
        #expect(twice.notices.count == 2, "a film with no gap over the cap said something")
    }

    // MARK: - Where the estimate and the figure come from

    @Test("10: the estimate is the size over the duration; without a size the bit rate over eight; with neither, none")
    func theEstimate() {
        // The real file of 2026-11-06: 47.6 GB over 5257.4 s.
        #expect(LongGapBudget.estimateBytesPerSecond(sourceBytes: 47_600_000_000, durationSeconds: 5_257.4, bitRate: 0)
                == 47_600_000_000 / 5_257.4)
        // The size is a measurement and the bit rate a claim: the size wins where both are known.
        #expect(LongGapBudget.estimateBytesPerSecond(sourceBytes: 10_000_000, durationSeconds: 10, bitRate: 80_000_000) == 1_000_000)
        // `avio_size`'s error, and an empty size, fall back to the bit rate.
        #expect(LongGapBudget.estimateBytesPerSecond(sourceBytes: -38, durationSeconds: 5_000, bitRate: 60_000_000) == 7_500_000)
        #expect(LongGapBudget.estimateBytesPerSecond(sourceBytes: 0, durationSeconds: 5_000, bitRate: 60_000_000) == 7_500_000)
        // Neither: nothing to estimate from.
        #expect(LongGapBudget.estimateBytesPerSecond(sourceBytes: -1, durationSeconds: 5_000, bitRate: 0) == nil)
        #expect(LongGapBudget.estimateBytesPerSecond(sourceBytes: 5, durationSeconds: 0, bitRate: -7) == nil)
    }

    @Test("11: the planner reads the estimate off the real source (its size over the container's duration) and holds the exception to the figure it is given")
    func theBudgetIsWiredThroughARealSource() throws {
        let fixture = try #require(Bundle.module.url(
            forResource: "h264_aac", withExtension: "mkv", subdirectory: "Fixtures"
        ))
        var opened: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&opened, fixture.path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&opened) }
        let context = try #require(opened)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let videoIndex = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        #expect(videoIndex >= 0)
        let stream = try #require(context.pointee.streams[Int(videoIndex)])
        // The keyframes below are in milliseconds.
        try #require(stream.pointee.time_base.num == 1 && stream.pointee.time_base.den == 1_000)

        // The fixture is a few seconds long and the film this stands in for 30 minutes: only the container's duration is
        // changed, the file's size is the source's own. The index is the closing-credits film, handed in as a cached map.
        context.pointee.duration = 1_800 * Int64(AV_TIME_BASE)
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.path)
        let fileBytes = try #require((attributes[.size] as? NSNumber)?.int64Value)
        // The source's own answer to its size, which is what the estimate reads.
        #expect(avio_size(context.pointee.pb) == fileBytes)

        let keyframes = filmWithTwoLongGOPsAtTheEnd()
        // What the planner must have estimated for the 130 s gap: the file's bytes per second of the 30 minutes.
        let segmentBytes = Double(fileBytes) / 1_800 * 130
        let share = LongGapBudget.maxShareOfAvailableMemory
        // A budget 1 % under, and 1 % over, that estimate: the verdict flips between the two or the estimate is not this one.
        let under = Int64(segmentBytes * 0.99 / share)
        let over = Int64(segmentBytes * 1.01 / share)
        func basis(_ available: Int64) -> SegmentPlan.Basis? {
            SegmentPlan.buildReportingPosition(
                input: context, videoStreamIndex: videoIndex, targetSeconds: 6,
                cachedKeyframes: keyframes, availableMemory: { available }
            ).plan?.basis
        }
        #expect(basis(over) == .keyframeIndex)
        #expect(basis(under) == .uniform)
        // `build`, which `SegmentPlanProbe` calls, hands the figure on the same way.
        func builtBasis(_ available: Int64) -> SegmentPlan.Basis? {
            SegmentPlan.build(
                input: context, videoStreamIndex: videoIndex, targetSeconds: 6,
                cachedKeyframes: keyframes, availableMemory: { available }
            )?.basis
        }
        #expect(builtBasis(over) == .keyframeIndex)
        #expect(builtBasis(under) == .uniform)
        // And with no figure for the memory (the Mac) the same index is planned whatever the estimate.
        let withoutFigure = SegmentPlan.buildReportingPosition(
            input: context, videoStreamIndex: videoIndex, targetSeconds: 6,
            cachedKeyframes: keyframes, availableMemory: { nil }
        ).plan
        #expect(withoutFigure?.basis == .keyframeIndex)
    }

    // MARK: - The device's figure

    @Test("12: on a Mac - macOS, an iOS app running on a Mac, Mac Catalyst - there is no figure and the OS is not asked; on a device it is what the OS says, 0 included")
    func theDeviceFigureOnAMacAndOnADevice() {
        let reads = Reads()
        // The Mac: no figure, and the closure that would ask the OS is not called.
        #expect(LongGapBudget.deviceFigure(isOnMac: true, osProcAvailable: { reads.memory += 1; return 3 << 30 }) == nil)
        #expect(reads.memory == 0, "the OS was asked on a Mac")
        // The counter-proof, the very same closure off the Mac: it is called once and its answer is the figure.
        #expect(LongGapBudget.deviceFigure(isOnMac: false, osProcAvailable: { reads.memory += 1; return 3 << 30 }) == 3 << 30)
        #expect(reads.memory == 1)
        // 0 - a process that is not an app, or one over its limit - is a figure and not "none".
        #expect(LongGapBudget.deviceFigure(isOnMac: false, osProcAvailable: { 0 }) == 0)
    }

    @Test("12b: the figure decides: 0 from a device grants nothing, and the same index on a Mac is planned whatever the OS would say")
    func theDeviceFigureDecides() {
        let film = filmWithTwoLongGOPsAtTheEnd()
        // A segment of 975 MB (60 Mbit/s), asked of the figure that `deviceAvailableBytes` makes from these inputs.
        func planned(isOnMac: Bool, osProcAvailable: Int64) -> Bool {
            let figure = LongGapBudget(
                bytesPerSecond: { 7_500_000 },
                availableBytes: { LongGapBudget.deviceFigure(isOnMac: isOnMac, osProcAvailable: { osProcAvailable }) },
                notice: { _ in }
            )
            return plan(film, figure) != nil
        }
        #expect(!planned(isOnMac: false, osProcAvailable: 0))
        #expect(!planned(isOnMac: false, osProcAvailable: 2 << 30))
        #expect(planned(isOnMac: false, osProcAvailable: 8 << 30))
        #expect(planned(isOnMac: true, osProcAvailable: 0))
        #expect(planned(isOnMac: true, osProcAvailable: 2 << 30))
    }

    // What the platform wrapper makes of its flags - `isiOSAppOnMac` on iOS, `targetEnvironment(macCatalyst)` - is compiled
    // only for those platforms and is not run here: no iPhone or iPad app and no Catalyst build runs in this test target.
    // The one wrapper this target does run is the macOS one.
    #if os(macOS)
    @Test("12c: the platform wrapper on a Mac has no figure")
    func theWrapperOnAMac() {
        #expect(LongGapBudget.deviceAvailableBytes() == nil)
    }
    #endif
}
