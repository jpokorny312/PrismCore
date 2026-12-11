import Testing
import Foundation
import Libavutil
@testable import PrismCore

/// The parts of "an audio packet the decoder cannot decode, after the join, is thrown
/// away" that need no media: the budget (64 within ten seconds, then the stream ends),
/// when the host is told, the sound's timeline across the hole, and which libav errors
/// mean "this packet cannot be decoded". What the pipeline does with real packets is
/// `LiveInputTests`.
@Suite("Audio packets thrown away after the join")
struct AudioDropLedgerTests {

    private let second: UInt64 = 1_000_000_000
    private let millisecond: UInt64 = 1_000_000

    // MARK: - The budget

    @Test("64 packets within ten seconds are let through; the 65th is the end of the stream")
    func testTheSixtyFifthWithinTenSecondsGivesUp() {
        var ledger = AudioDropLedger()
        for index in 0..<64 {
            let verdict = ledger.record(at: UInt64(index) * 100 * millisecond)   // one every 100 ms: the 64th at 6.3 s
            guard case .discard = verdict else {
                Issue.record("packet \(index + 1) was refused: \(verdict)")
                return
            }
        }
        #expect(ledger.total == 64)
        #expect(ledger.record(at: 6_400 * millisecond) == .giveUp)
        #expect(ledger.total == 64, "the packet that ended the stream was not thrown away")
    }

    @Test("The window slides: the 65th is counted against the oldest of the last 64, not against a block of time")
    func testTheWindowSlidesAndIsNotABlock() {
        var ledger = AudioDropLedger()
        // 64 in the middle of a block of ten seconds (5 s .. 6.26 s) ...
        for index in 0..<64 {
            _ = ledger.record(at: 5 * second + UInt64(index) * 20 * millisecond)
        }
        // ... and the 65th across that block's edge (12 s): seven seconds after the first of them.
        #expect(ledger.record(at: 12 * second) == .giveUp, "a fixed block of ten seconds would have let 128 through in seven")
    }

    @Test("The budget comes back once the oldest discard is ten seconds old, and the ring then rotates")
    func testTheBudgetComesBackAndTheRingRotates() {
        var ledger = AudioDropLedger()
        for index in 0..<64 {
            _ = ledger.record(at: UInt64(index) * 100 * millisecond)   // 0 .. 6.3 s
        }
        // One nanosecond short of ten seconds after the first one: still inside its window.
        var early = ledger
        #expect(early.record(at: 10 * second - 1) == .giveUp)
        // Exactly ten seconds: the first is outside (the window is open at its far end) ...
        // (It is also ten seconds after the first line the host was told, so this one is told too.)
        #expect(ledger.record(at: 10 * second) == .discard(say: true))
        #expect(ledger.total == 65, "the total counts everything thrown away, over any number of windows")
        // ... and now the oldest of the last 64 is the second one (0.1 s): 10.05 s is not yet ten seconds after it.
        var tooSoon = ledger
        #expect(tooSoon.record(at: 10 * second + 50 * millisecond) == .giveUp)
        #expect(ledger.record(at: 10 * second + 100 * millisecond) == .discard(say: false))
    }

    @Test("A steady loss under the limit never ends the stream, however long it goes on; a steady loss over it does")
    func testASteadyRateIsJudgedByItsRateNotByItsLength() {
        // One packet every 0.2 s is 50 in ten seconds: for ten minutes, never refused.
        var slow = AudioDropLedger()
        for index in 0..<3_000 {
            let verdict = slow.record(at: UInt64(index) * 200 * millisecond)
            guard case .discard = verdict else {
                Issue.record("packet \(index + 1) of a steady 5 per second was refused at \(Double(index) * 0.2) s")
                return
            }
        }
        #expect(slow.total == 3_000)
        // One every 0.15 s is 66.7 in ten seconds: the 65th comes 9.6 s after the first.
        var fast = AudioDropLedger()
        var refusedAt: Int?
        for index in 0..<200 where refusedAt == nil {
            if fast.record(at: UInt64(index) * 150 * millisecond) == .giveUp { refusedAt = index + 1 }
        }
        #expect(refusedAt == 65)
    }

    @Test("The numbers are the order's: 64 packets, ten seconds, one line in ten seconds")
    func testTheConstants() {
        #expect(AudioDropLedger.limit == 64)
        #expect(AudioDropLedger.windowNanoseconds == 10 * second)
        #expect(AudioDropLedger.lineIntervalNanoseconds == 10 * second)
    }

    // MARK: - Telling the host

    @Test("The first discard is told, then at most one line in ten seconds")
    func testTheFirstDiscardIsToldAndThenOneLineEveryTenSeconds() {
        var ledger = AudioDropLedger()
        #expect(ledger.record(at: 3 * second) == .discard(say: true), "the first is always told")
        #expect(ledger.total == 1)
        #expect(ledger.record(at: 3 * second + 1) == .discard(say: false))
        #expect(ledger.record(at: 8 * second) == .discard(say: false))
        #expect(ledger.record(at: 13 * second - 1) == .discard(say: false), "one nanosecond short of ten seconds after the line")
        #expect(ledger.record(at: 13 * second) == .discard(say: true), "ten seconds after the line: told again, with the count so far")
        #expect(ledger.total == 5)
        #expect(ledger.record(at: 14 * second) == .discard(say: false), "the ten seconds start over with each line")
        #expect(ledger.record(at: 23 * second) == .discard(say: true))
        #expect(ledger.total == 7)
    }

    @Test("A discard the budget refuses is not counted and does not touch the lines")
    func testARefusedDiscardChangesNothing() {
        var ledger = AudioDropLedger()
        for index in 0..<64 { _ = ledger.record(at: UInt64(index) * 10 * millisecond) }
        let before = ledger
        #expect(ledger.record(at: 700 * millisecond) == .giveUp)
        #expect(ledger == before)
    }

    // MARK: - The sound's timeline across the hole

    /// 1536 samples is one AC-3 frame at 48 kHz: 32 ms.
    private let frame: Int64 = 1_536

    @Test("After a thrown-away packet the next buffer with a timestamp sits on its own timestamp, even where the count would have absorbed it")
    func testTheNextBufferAnchorsOnItsOwnTimestampAfterAHole() {
        var clock = AudioClock(sampleRate: 48_000)
        #expect(clock.timestamp(forSourceSample: 0, sampleCount: Int(frame)) == 0)
        clock.commit()
        // The packet at 1536 could not be decoded and was thrown away; the next one is at 3072.
        clock.noteDiscontinuity(skippedSamples: frame)
        // 32 ms is inside the 100 ms the clock absorbs as container quantization: without the call, this buffer
        // would be stamped 1536 and the sound would have slid 32 ms towards the picture, for good.
        #expect(clock.timestamp(forSourceSample: 2 * frame, sampleCount: Int(frame)) == 2 * frame)
        clock.commit()
        #expect(clock.nextSample == 3 * frame)
        // And the count goes on from there, sample-exact, as before.
        #expect(clock.timestamp(forSourceSample: 3 * frame, sampleCount: Int(frame)) == 3 * frame)
    }

    @Test("A buffer without a timestamp after the hole is stamped behind it, by the hole's length; a hole of unknown length leaves the count alone")
    func testABufferWithoutATimestampFollowsTheHole() {
        var known = AudioClock(sampleRate: 48_000)
        _ = known.timestamp(forSourceSample: 0, sampleCount: Int(frame))
        known.commit()
        known.noteDiscontinuity(skippedSamples: frame)
        #expect(known.timestamp(forSourceSample: nil, sampleCount: Int(frame)) == 2 * frame, "the packet that was thrown away left a silence of its own length")
        known.commit()
        // Two packets in a row: the holes add up.
        known.noteDiscontinuity(skippedSamples: frame)
        known.noteDiscontinuity(skippedSamples: frame)
        #expect(known.timestamp(forSourceSample: nil, sampleCount: Int(frame)) == 5 * frame)

        var unknown = AudioClock(sampleRate: 48_000)
        _ = unknown.timestamp(forSourceSample: 0, sampleCount: Int(frame))
        unknown.commit()
        unknown.noteDiscontinuity(skippedSamples: nil)
        #expect(unknown.timestamp(forSourceSample: nil, sampleCount: Int(frame)) == frame, "nothing is known about the hole: the count goes on")
    }

    @Test("Before the first buffer there is nothing to be discontinuous with")
    func testAHoleBeforeTheFirstBufferChangesNothing() {
        var clock = AudioClock(sampleRate: 48_000)
        clock.noteDiscontinuity(skippedSamples: frame)
        #expect(clock.isAnchored == false)
        #expect(clock.nextSample == 0)
        #expect(clock.timestamp(forSourceSample: 100_000, sampleCount: Int(frame)) == 100_000)
    }

    // MARK: - Which libav errors say "this packet cannot be decoded"

    @Test("Bad data and the AC-3 parser's own verdicts are a packet that cannot be decoded; resources, the caller's mistakes and the ends of a stream are not")
    func testWhichErrorsAreAPacketThatCannotBeDecoded() {
        let undecodable = SoftwareAudioDecoder.isUndecodableContent
        #expect(undecodable(swift_AVERROR_INVALIDDATA()))
        #expect(undecodable(swift_AVERROR_PATCHWELCOME()))
        // libavcodec's AC-3 header parser (`AAC_AC3_PARSE_ERROR_*`) answers -0x1030c0a ... -0x7030c0a. -16976906 is the
        // first of them, the code the log of a live channel ended its fast player with (the fix's reason).
        #expect(undecodable(-16_976_906))
        #expect(-16_976_906 == -0x1030c0a)
        for tag in 1...7 {
            let code = -(Int32(tag) << 24) - 0x030c0a
            #expect(undecodable(code), "AAC_AC3_PARSE_ERROR #\(tag): \(code)")
        }
        // Next to the family, not in it.
        #expect(!undecodable(-0x030c0a))
        #expect(!undecodable(-(8 << 24) - 0x030c0a))
        #expect(!undecodable(-(Int32(1) << 24) - 0x030c0b))
        // What is not about the packet at all.
        #expect(!undecodable(swift_AVERROR(ENOMEM)))
        #expect(!undecodable(swift_AVERROR(EINVAL)))
        #expect(!undecodable(swift_AVERROR(EAGAIN)))
        #expect(!undecodable(swift_AVERROR(EIO)))
        #expect(!undecodable(swift_AVERROR_EOF()))
        #expect(!undecodable(swift_AVERROR_EXIT()))
        #expect(!undecodable(-1))
        #expect(!undecodable(0))
    }
}
