import Testing
import Foundation
import CoreMedia
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// The join of a live stream whose probe left it **without parameter sets** (B1.1): the
/// analysis ended before the first SPS and PPS came (a channel entered mid-GOP), so the
/// decoder has none of its own, and a keyframe that carries none either starts it blind.
///
/// The pure parts are tested with bytes and numbers (the rule per packet, the budget's
/// arithmetic); the join itself with a transport stream made out of the committed
/// fixture at test time, whose keyframes have their SPS and PPS **taken out in place**
/// (`TransportStreamFixture.withoutParameterSets`). Each claim about a stream that waits
/// has its counterpart in the same suite: the same bytes with the parameter sets in the
/// probe (it does not wait), as a film (it never does), with the rule off (the old rule).
@Suite("Live start join", .serialized)
struct LiveStartJoinTests {

    // MARK: - The rule for one packet

    private let startCode: [UInt8] = [0, 0, 0, 1]
    private let payload: [UInt8] = [0xAB, 0xCD, 0xEF]

    /// The scan of a packet made of NAL units with these header bytes (an H.264 header is one
    /// byte, an HEVC one is two).
    private func summary(_ headers: [[UInt8]], codec: AnnexBScan.Codec) -> AccessUnitSummary {
        let bytes = headers.flatMap { startCode + $0 + payload }
        return bytes.withUnsafeBufferPointer { AnnexBScan.summary(of: $0, codec: codec) }
    }

    private let sps: [UInt8] = [0x67], pps: [UInt8] = [0x68], idr: [UInt8] = [0x65], slice: [UInt8] = [0x41]

    @Test("A stream with no extradata is joined only at a keyframe that carries an SPS and a PPS")
    func testWithoutExtradataTheJoinNeedsAKeyframeThatCarriesTheParameterSets() {
        func decide(key: Bool, _ units: [[UInt8]]) -> AnnexBScan.JoinDecision {
            AnnexBScan.joinDecision(
                isKeyframe: key, needsParameterSets: true, summary: summary(units, codec: .h264), codec: .h264
            )
        }
        #expect(decide(key: true, [sps, pps, idr]) == .join)
        #expect(decide(key: true, [idr]) == .skipWaitingForParameterSets)
        // Each of the two is told from the other (a rule that read an SPS as a PPS passes the first line).
        #expect(decide(key: true, [sps, idr]) == .skipWaitingForParameterSets)
        #expect(decide(key: true, [pps, idr]) == .skipWaitingForParameterSets)
        // The keyframe flag is the first condition, as it always was: parameter sets in a packet that
        // is no keyframe do not make a start.
        #expect(decide(key: false, [sps, pps, slice]) == .skipNotKeyframe)
        #expect(decide(key: false, [slice]) == .skipNotKeyframe)
    }

    @Test("HEVC needs its VPS as well: a keyframe with an SPS and a PPS and no VPS is passed over")
    func testHEVCNeedsAVideoParameterSetToo() {
        let vps: [UInt8] = [0x40, 0x01], hevcSPS: [UInt8] = [0x42, 0x01], hevcPPS: [UInt8] = [0x44, 0x01]
        let hevcIDR: [UInt8] = [0x26, 0x01]
        func decide(_ units: [[UInt8]]) -> AnnexBScan.JoinDecision {
            AnnexBScan.joinDecision(
                isKeyframe: true, needsParameterSets: true, summary: summary(units, codec: .hevc), codec: .hevc
            )
        }
        #expect(decide([vps, hevcSPS, hevcPPS, hevcIDR]) == .join)
        #expect(decide([hevcSPS, hevcPPS, hevcIDR]) == .skipWaitingForParameterSets)
        #expect(decide([vps, hevcPPS, hevcIDR]) == .skipWaitingForParameterSets)
        #expect(decide([hevcIDR]) == .skipWaitingForParameterSets)
    }

    @Test("A stream that has its parameter sets from the probe is joined at any keyframe, and only at one")
    func testAStreamWithExtradataIsJoinedAtAnyKeyframe() {
        func decide(key: Bool, _ units: [[UInt8]]) -> AnnexBScan.JoinDecision {
            AnnexBScan.joinDecision(
                isKeyframe: key, needsParameterSets: false, summary: summary(units, codec: .h264), codec: .h264
            )
        }
        #expect(decide(key: true, [idr]) == .join, "the decoder has the parameter sets: the keyframe need not carry them")
        #expect(decide(key: true, [sps, pps, idr]) == .join)
        #expect(decide(key: false, [slice]) == .skipNotKeyframe)
        #expect(decide(key: false, [sps, pps, slice]) == .skipNotKeyframe)
    }

    @Test("When the bytes cannot be read the rule is the old one: the keyframe flag alone")
    func testBytesThatCannotBeReadFallBackToTheKeyframeFlag() {
        // Length-prefixed H.264 (a Matroska's): no start code in the first bytes, so not Annex B.
        let avcc: [UInt8] = [0, 0, 0, 5, 0x65, 0xAB, 0xCD, 0xEF, 0x11]
        let notAnnexB = avcc.withUnsafeBufferPointer { AnnexBScan.summary(of: $0, codec: .h264) }
        try? #require(!notAnnexB.isAnnexB)
        #expect(AnnexBScan.joinDecision(isKeyframe: true, needsParameterSets: true, summary: notAnnexB, codec: .h264) == .join)
        // No scan was made (an empty packet, or a codec with no NAL units): the same.
        #expect(AnnexBScan.joinDecision(isKeyframe: true, needsParameterSets: true, summary: nil, codec: .h264) == .join)
        #expect(AnnexBScan.joinDecision(isKeyframe: true, needsParameterSets: true, summary: nil, codec: nil) == .join)
        // And a packet that is no keyframe is passed over whatever the bytes are.
        #expect(AnnexBScan.joinDecision(isKeyframe: false, needsParameterSets: true, summary: notAnnexB, codec: .h264) == .skipNotKeyframe)
    }

    @Test("Only H.264 and HEVC streams without extradata need parameter sets from the stream")
    func testWhichStreamsNeedParameterSetsFromTheStream() {
        typealias Pipeline = SoftwarePlaybackPipeline
        #expect(Pipeline.joinNeedsParameterSets(codec: AV_CODEC_ID_H264, extradataSize: 0))
        #expect(Pipeline.joinNeedsParameterSets(codec: AV_CODEC_ID_HEVC, extradataSize: 0))
        #expect(!Pipeline.joinNeedsParameterSets(codec: AV_CODEC_ID_H264, extradataSize: 38), "the probe found them")
        #expect(!Pipeline.joinNeedsParameterSets(codec: AV_CODEC_ID_HEVC, extradataSize: 120))
        // Codecs whose headers are not parameter sets in the NAL sense have nothing to wait for.
        #expect(!Pipeline.joinNeedsParameterSets(codec: AV_CODEC_ID_MPEG2VIDEO, extradataSize: 0))
        #expect(!Pipeline.joinNeedsParameterSets(codec: AV_CODEC_ID_VP9, extradataSize: 0))
    }

    // MARK: - The budget's arithmetic

    private let hostStart: UInt64 = 1_000_000_000_000

    @Test("The deadline is the budget counted from the host's start of the load, less a second kept back")
    func testTheDeadlineIsTheBudgetLessASecond() {
        let seconds: UInt64 = 1_000_000_000
        #expect(LiveStartBudget(loadStart: hostStart, budgetMilliseconds: 6000).deadline == hostStart + 5 * seconds)
        #expect(LiveStartBudget(loadStart: hostStart, budgetMilliseconds: 1001).deadline == hostStart + 1_000_000)
        // Nothing to keep back from a budget of a second or less: the deadline is the start itself.
        #expect(LiveStartBudget(loadStart: hostStart, budgetMilliseconds: 1000).deadline == hostStart)
        #expect(LiveStartBudget(loadStart: hostStart, budgetMilliseconds: 400).deadline == hostStart)
        // No budget, no deadline: a film, and every host that does not set one.
        #expect(LiveStartBudget(loadStart: hostStart, budgetMilliseconds: 0).deadline == nil)
        #expect(LiveStartBudget.none.deadline == nil)
    }

    @Test("The wait ends at the first video packet plus the wait, or at the deadline if that is earlier")
    func testTheWaitEndsAtTheEarlierOfTheTwo() {
        let seconds: UInt64 = 1_000_000_000
        let first = hostStart + 2_500_000_000      // the probe took 2.5 s
        let deadline = hostStart + 5 * seconds
        // No deadline: the wait alone.
        #expect(LiveStartBudget.parameterSetWaitEnd(firstVideoPacketAt: first, waitMilliseconds: 3000, deadline: nil) == first + 3 * seconds)
        // A deadline earlier than the wait's end wins…
        #expect(LiveStartBudget.parameterSetWaitEnd(firstVideoPacketAt: first, waitMilliseconds: 3000, deadline: deadline) == deadline)
        // …and one later than it does not.
        #expect(LiveStartBudget.parameterSetWaitEnd(firstVideoPacketAt: first, waitMilliseconds: 1000, deadline: deadline) == first + seconds)
        // A deadline that has passed before the first packet came ends the wait at once.
        #expect(LiveStartBudget.parameterSetWaitEnd(firstVideoPacketAt: deadline + seconds, waitMilliseconds: 3000, deadline: deadline) == deadline)
        // A wait of nothing ends at the first packet.
        #expect(LiveStartBudget.parameterSetWaitEnd(firstVideoPacketAt: first, waitMilliseconds: 0, deadline: nil) == first)
    }

    @Test("A retry of VideoToolbox needs a second and a half before the deadline, and none without one")
    func testARetryNeedsRoomBeforeTheDeadline() {
        let deadline = hostStart + 5_000_000_000
        let needed: UInt64 = 1_500_000_000
        #expect(LiveStartBudget.allowsHardwareRetry(at: deadline - needed - 1, deadline: deadline))
        #expect(!LiveStartBudget.allowsHardwareRetry(at: deadline - needed, deadline: deadline), "the room is a strict one")
        #expect(!LiveStartBudget.allowsHardwareRetry(at: deadline, deadline: deadline))
        #expect(!LiveStartBudget.allowsHardwareRetry(at: deadline + 1, deadline: deadline))
        #expect(LiveStartBudget.allowsHardwareRetry(at: hostStart + 100 * 1_000_000_000, deadline: nil), "no budget bounds nothing")
    }

    @Test("The tuning's two new settings default to the old behaviour and are part of what makes two tunings equal")
    func testTheTuningsNewSettings() {
        let tuning = LiveTuning()
        #expect(tuning.parameterSetWaitMilliseconds == 3000)
        #expect(tuning.startBudgetMilliseconds == 0, "no budget unless the host sets one")
        let set = LiveTuning(
            skipUndecodableBeforeFirstKeyframe: false, parameterSetWaitMilliseconds: 1500, startBudgetMilliseconds: 6000
        )
        #expect(set.parameterSetWaitMilliseconds == 1500)
        #expect(set.startBudgetMilliseconds == 6000)
        #expect(!set.skipUndecodableBeforeFirstKeyframe, "the setting before them is where it was")
        #expect(LiveTuning(parameterSetWaitMilliseconds: 1500) != tuning)
        #expect(LiveTuning(startBudgetMilliseconds: 6000) != tuning)
        #expect(LiveTuning(parameterSetWaitMilliseconds: 3000, startBudgetMilliseconds: 0) == tuning)
    }

    // MARK: - The join of a stream with no parameter sets

    /// A channel entered `leadingPictures` pictures before a keyframe, with the parameter sets
    /// of some of its keyframes taken out of the stream.
    private struct Channel {
        let stream: TransportStreamFixture
        let leadingPictures: Int
        /// When each keyframe of the stream is shown, on the stream's own axis, in order.
        let keyframeSeconds: [Double]
        /// The number of video packets before each keyframe, in order.
        let packetsBeforeKeyframe: [Int]
    }

    /// - Parameter keyframes: which keyframes lose their parameter sets, counted from the one the
    ///   join can start on (0); `nil`: every keyframe of the stream does.
    private func makeChannel(leadingPictures: Int = 2, withoutParameterSetsIn keyframes: Set<Int>?) throws -> Channel {
        let cut = try TransportStreamFixture.load().joined(picturesBeforeKeyframe: leadingPictures)
        let stream = try cut.stream.withoutParameterSets(inKeyframes: keyframes)
        let video = stream.pesStarts(pid: TransportStreamFixture.videoPID)
        let keyframeIndices = video.indices.filter { video[$0].isKeyframe }
        return Channel(
            stream: stream, leadingPictures: leadingPictures,
            keyframeSeconds: try keyframeIndices.map { try stream.presentationSeconds(ofPESStartingIn: video[$0].packet) },
            packetsBeforeKeyframe: keyframeIndices
        )
    }

    /// What the probe left of the video stream's extradata, for a channel the way the app probes it -
    /// through a relay, with the channel's own tuning.
    private struct Probe {
        let source: ProbedSource
        let extradataSize: Int
    }

    private func probe(_ url: URL, live: LiveTuning) async throws -> Probe {
        let source = try await SourceProbe.openDetached(url: url, live: live)
        let size = try withExtendedLifetime(source) { () -> Int in
            let context = try #require(source.peekContextForTesting())
            try #require(context.pointee.pb.pointee.seekable == 0, "the relay's input must not be seekable")
            let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
            let stream = try #require(context.pointee.streams[Int(index)])
            return Int(stream.pointee.codecpar.pointee.extradata_size)
        }
        return Probe(source: source, extradataSize: size)
    }

    private struct FirstAccessUnit: Equatable {
        let key: Bool
        let sps: Bool
        let pps: Bool
    }

    private func firstAccessUnits(_ events: EventLog) -> [FirstAccessUnit] {
        events.events.compactMap { event in
            guard case .firstAccessUnit(let key, _, let sps, let pps, _) = event else { return nil }
            return FirstAccessUnit(key: key, sps: sps, pps: pps)
        }
    }

    private func skippedWaitingEvents(_ events: EventLog) -> [Int] {
        events.events.compactMap { event in
            guard case .skippedWaitingForParameterSets(let count) = event else { return nil }
            return count
        }
    }

    private func failure(_ error: (any Error)?) -> SoftwarePlaybackPipeline.Failure? {
        error as? SoftwarePlaybackPipeline.Failure
    }

    @Test("The join waits for the keyframe that carries the parameter sets, and counts the keyframes it passed over")
    func testTheJoinWaitsForTheKeyframeThatCarriesTheParameterSets() async throws {
        // Entered two pictures before a keyframe whose SPS and PPS are gone; the next keyframe, two
        // seconds on, has them.
        let channel = try makeChannel(withoutParameterSetsIn: [0])
        let relay = try await StreamRelay.start(serving: channel.stream)
        defer { relay.stop() }
        let tuning = LiveTuning()
        let probe = try await probe(relay.url, live: tuning)
        // The precondition that makes the test say something: the analysis ended before the second
        // keyframe, so the decoder has no parameter sets of its own.
        try #require(probe.extradataSize == 0, "the probe found the parameter sets: the stream does not wait")

        let rig = StartRig(live: tuning)
        try rig.pipeline.load(probed: probe.source)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 6)

        #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
        // Every packet before the second keyframe was passed over - the two leading pictures, the first
        // keyframe, the pictures behind it - and exactly one of them was a keyframe without parameter sets.
        #expect(rig.pipeline.skippedPackets.video == channel.packetsBeforeKeyframe[1])
        #expect(rig.pipeline.skippedForParameterSets == 1)
        let first = try #require(rig.firstPictureSeconds)
        #expect(abs(first - channel.keyframeSeconds[1]) < 0.001, "the first picture is the second keyframe's")
        // What the log says: the join began at a keyframe that carries what a decoder needs, and says
        // what it passed over before it.
        #expect(firstAccessUnits(rig.events) == [FirstAccessUnit(key: true, sps: true, pps: true)])
        #expect(skippedWaitingEvents(rig.events) == [1])
        let order = rig.events.moments.filter {
            if case .skippedWaitingForParameterSets = $0 { return true }
            return $0 == .firstStartablePacket || $0 == .blankedFirstAccessUnit
        }
        #expect(order == [.skippedWaitingForParameterSets(count: 1), .firstStartablePacket, .blankedFirstAccessUnit])
    }

    @Test("The same bytes with the parameter sets in the probe are joined at the first keyframe, which carries none")
    func testAStreamWhoseProbeFoundItsParameterSetsDoesNotWait() async throws {
        let channel = try makeChannel(withoutParameterSetsIn: [0])
        let relay = try await StreamRelay.start(serving: channel.stream)
        defer { relay.stop() }
        // An analysis long enough to reach the second keyframe, which carries them.
        let tuning = LiveTuning(analyzeDurationMicroseconds: 8_000_000)
        let probe = try await probe(relay.url, live: tuning)
        try #require(probe.extradataSize > 0, "the probe did not reach the second keyframe")

        let rig = StartRig(live: tuning)
        try rig.pipeline.load(probed: probe.source)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 6)

        #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
        #expect(rig.pipeline.skippedPackets.video == channel.leadingPictures)
        #expect(rig.pipeline.skippedForParameterSets == 0)
        let first = try #require(rig.firstPictureSeconds)
        #expect(abs(first - channel.keyframeSeconds[0]) < 0.001, "the first keyframe is the first picture")
        #expect(firstAccessUnits(rig.events) == [FirstAccessUnit(key: true, sps: false, pps: false)])
        #expect(skippedWaitingEvents(rig.events).isEmpty, "there was nothing to wait for: nothing is said")
    }

    @Test("A film is never made to wait for parameter sets: no join, no wait, no clock read, no event")
    func testAFilmIsNotAskedForParameterSets() throws {
        let channel = try makeChannel(withoutParameterSetsIn: nil)
        // A film is a file: it is loaded by its URL, and rewound.
        let file = try channel.stream.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let clock = TickingClock(start: hostStart, stepMilliseconds: 250)
        let film = StartRig(live: nil, clock: clock)
        // What the decoder makes of a picture with no parameter sets is its own matter: the film gives it
        // everything, as it always did.
        let thrown = StartRig.failure { try film.pipeline.load(url: file) }
        defer { film.pipeline.stop() }

        #expect(failure(thrown) != .noParameterSets)
        #expect(film.pipeline.skippedPackets.video == 0)
        #expect(film.pipeline.skippedForParameterSets == 0)
        #expect(clock.readings.isEmpty, "a film has no start budget and reads no clock for one")
        #expect(film.events.events.isEmpty)
    }

    @Test("A wait of zero turns the rule off: the first keyframe joins whether it carries parameter sets or not")
    func testAWaitOfZeroIsTheOldRule() async throws {
        let channel = try makeChannel(withoutParameterSetsIn: nil)
        let relay = try await StreamRelay.start(serving: channel.stream)
        defer { relay.stop() }
        let tuning = LiveTuning(parameterSetWaitMilliseconds: 0)
        let probe = try await probe(relay.url, live: tuning)
        try #require(probe.extradataSize == 0)

        let rig = StartRig(live: tuning)
        // The decoder is started on a keyframe that holds no parameter sets and says what it likes
        // about it - which is the old rule's, and not this one's.
        let thrown = StartRig.failure { try rig.pipeline.load(probed: probe.source) }
        defer { rig.pipeline.stop() }

        #expect(failure(thrown) != .noParameterSets)
        #expect(rig.pipeline.skippedPackets.video == channel.leadingPictures)
        #expect(rig.pipeline.skippedForParameterSets == 0)
        #expect(firstAccessUnits(rig.events) == [FirstAccessUnit(key: true, sps: false, pps: false)])
        #expect(skippedWaitingEvents(rig.events).isEmpty)
    }

    // MARK: - The wait's end, on a clock the test holds

    /// A load of the channel with no parameter sets in any keyframe, on a clock that moves a quarter
    /// of a second every time it is read and begins `afterHostStart` after the host's start of the load
    /// (the probe's time). What it ends with, and the clock.
    private struct FailedWait {
        let thrown: (any Error)?
        let clock: TickingClock
        let rig: StartRig
    }

    private func waitForever(
        tuning: LiveTuning, probeTook afterHostStart: UInt64 = 2_500_000_000, relay: URL
    ) async throws -> FailedWait {
        let probe = try await probe(relay, live: tuning)
        try #require(probe.extradataSize == 0, "the probe found parameter sets: nothing is waited for")
        let clock = TickingClock(start: hostStart + afterHostStart, stepMilliseconds: 250)
        let rig = StartRig(live: tuning, clock: clock)
        let thrown = StartRig.failure {
            try rig.pipeline.load(probed: probe.source, loadStartedAt: hostStart)
        }
        return FailedWait(thrown: thrown, clock: clock, rig: rig)
    }

    @Test("With no budget the wait ends three seconds after the first video packet, in a failure that names its cause")
    func testTheWaitEndsThreeSecondsAfterTheFirstVideoPacket() async throws {
        let channel = try makeChannel(withoutParameterSetsIn: nil)
        let relay = try await StreamRelay.start(serving: channel.stream)
        defer { relay.stop() }
        let waited = try await waitForever(tuning: LiveTuning(), relay: relay.url)
        defer { waited.rig.pipeline.stop() }

        #expect(failure(waited.thrown) == .noParameterSets, "\(String(describing: waited.thrown))")
        #expect(waited.rig.pipeline.state == .failed)
        // The first reading is the first video packet's, and the failure is the first reading at or after
        // three seconds on: the readings are a quarter of a second apart, so it is exactly three.
        let first = try #require(waited.clock.readings.first)
        let last = try #require(waited.clock.last)
        #expect(last - first == 3_000_000_000, "the wait ended \(Double(last - first) / 1e9) s after the first packet")
        // What it passed over is counted, and the log says so before the failure.
        #expect(waited.rig.pipeline.skippedForParameterSets >= 1)
        #expect(skippedWaitingEvents(waited.rig.events) == [waited.rig.pipeline.skippedForParameterSets])
        #expect(waited.rig.video.enqueued.isEmpty, "no picture came")
    }

    @Test("With the host's budget the wait ends at its deadline: a probe of 2.5 s and no parameter sets ever fail at 5.0 s, before the 6 s limit")
    func testTheDeadlineEndsTheWaitBeforeTheHostsLimit() async throws {
        let channel = try makeChannel(withoutParameterSetsIn: nil)
        let relay = try await StreamRelay.start(serving: channel.stream)
        defer { relay.stop() }

        // The app's budget: its picture limit of 6 s, counted from before the probe, which took 2.5 s.
        let budgeted = try await waitForever(tuning: LiveTuning(startBudgetMilliseconds: 6000), relay: relay.url)
        defer { budgeted.rig.pipeline.stop() }
        #expect(failure(budgeted.thrown) == .noParameterSets, "\(String(describing: budgeted.thrown))")
        let budgetedEnd = try #require(budgeted.clock.last) - hostStart
        #expect(budgetedEnd <= 5_000_000_000, "the failure came \(Double(budgetedEnd) / 1e9) s after the host's start")
        #expect(budgetedEnd == 5_000_000_000, "…and not earlier than the deadline either")
        #expect(budgetedEnd < 6_000_000_000, "the host's own limit has not fired yet")

        // The same load with no budget waits the whole three seconds: 2.5 s of probe and 3 s of wait is
        // after the limit - which is the order the budget exists to change.
        let free = try await waitForever(tuning: LiveTuning(startBudgetMilliseconds: 0), relay: relay.url)
        defer { free.rig.pipeline.stop() }
        #expect(failure(free.thrown) == .noParameterSets)
        let freeEnd = try #require(free.clock.last) - hostStart
        #expect(freeEnd == 5_500_000_000)
        #expect(freeEnd < 6_000_000_000)
        // …and with a probe that took longer it is not the same: 3.5 s of probe + 3 s of wait is 6.5 s, past
        // the limit, which the budget turns back to the deadline.
        let slowProbeFree = try await waitForever(tuning: LiveTuning(), probeTook: 3_500_000_000, relay: relay.url)
        defer { slowProbeFree.rig.pipeline.stop() }
        #expect((try #require(slowProbeFree.clock.last)) - hostStart == 6_500_000_000)
        let slowProbeBudgeted = try await waitForever(
            tuning: LiveTuning(startBudgetMilliseconds: 6000), probeTook: 3_500_000_000, relay: relay.url
        )
        defer { slowProbeBudgeted.rig.pipeline.stop() }
        #expect((try #require(slowProbeBudgeted.clock.last)) - hostStart == 5_000_000_000)
    }

    @Test("The wait is the tuning's: a wait of one second ends one second after the first video packet")
    func testTheWaitIsTheTuningsWait() async throws {
        let channel = try makeChannel(withoutParameterSetsIn: nil)
        let relay = try await StreamRelay.start(serving: channel.stream)
        defer { relay.stop() }
        let waited = try await waitForever(tuning: LiveTuning(parameterSetWaitMilliseconds: 1000), relay: relay.url)
        defer { waited.rig.pipeline.stop() }
        #expect(failure(waited.thrown) == .noParameterSets, "\(String(describing: waited.thrown))")
        let first = try #require(waited.clock.readings.first)
        #expect(try #require(waited.clock.last) - first == 1_000_000_000)
    }
}
