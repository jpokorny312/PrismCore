import Testing
import Foundation
import CoreMedia
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// The events that are measurements of a start rather than moments of it
/// (`firstAccessUnit`, `firstPictureFields`, `routedByParameterSets`) carry numbers
/// that depend on the stream. The tests that pin the **order** of a start's events
/// (`LiveGateTests`) compare them with those numbers blanked, so that an order test
/// does not need to know how big the first keyframe of a fixture is; what the
/// numbers say is pinned where the events are made (`LiveStartEventsTests`).
extension LiveEvent {
    static let blankedFirstAccessUnit = LiveEvent.firstAccessUnit(
        key: false, idr: false, sps: false, pps: false, byteCount: 0
    )

    /// This event with the numbers of a measurement blanked (anything else as it is).
    var blanked: LiveEvent {
        switch self {
        case .firstAccessUnit: return .blankedFirstAccessUnit
        default: return self
        }
    }
}

extension EventLog {
    /// What the pipeline told, in order, with the measurements' numbers blanked.
    var moments: [LiveEvent] { events.map(\.blanked) }
}

/// The monotonic clock of a pipeline under test (`SoftwarePlaybackPipeline.Timing.now`),
/// by hand: it starts at a value the test chose and moves on by `step` every time it
/// is read, so that "the pipeline waited three seconds" is a number of readings and not
/// three seconds of a test. Every reading is written down, in order.
final class TickingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var next: UInt64
    private let step: UInt64
    private var stored: [UInt64] = []

    /// - Parameters:
    ///   - start: the first reading, in nanoseconds.
    ///   - stepMilliseconds: what each reading adds to the next.
    init(start: UInt64, stepMilliseconds: UInt64) {
        next = start
        step = stepMilliseconds * 1_000_000
    }

    var now: @Sendable () -> UInt64 {
        { [self] in
            lock.withLock {
                let reading = next
                stored.append(reading)
                next += step
                return reading
            }
        }
    }

    /// Every reading, oldest first.
    var readings: [UInt64] { lock.withLock { stored } }
    /// The newest reading, `nil` if the clock has not been read.
    var last: UInt64? { lock.withLock { stored.last } }
}

/// A loopback relay for one transport stream: every request gets the whole stream as a plain
/// 200, no `Accept-Ranges` - what the app's own relay in front of a tuner does. The input FFmpeg
/// opens on it reports that it cannot seek, so a live pipeline adopts it where the probe left it
/// (no rewind, no second open): what a live channel is. A file on disk is seekable, and a pipeline
/// that loads one **rewinds** it - another start, with other packets - so a test of how a live
/// stream is joined must not use one.
struct StreamRelay {
    let origin: ScriptedHTTPServer
    let url: URL

    static func start(serving stream: TransportStreamFixture) async throws -> StreamRelay {
        let body = stream.data
        let origin = try ScriptedHTTPServer { _ in
            .respond(status: 200, headers: ["Content-Type": "video/mp2t"], body: body)
        }
        let root = try await origin.start()
        return StreamRelay(origin: origin, url: root.appendingPathComponent("live.ts"))
    }

    func stop() { origin.stop() }
}

/// A live pipeline on recording renderers and the CPU decoder (one deterministic route),
/// with its events written down: what the tests of a start load a stream into. `live`
/// nil is a film. A `clock` replaces the pipeline's own (`Timing.now`).
struct StartRig {
    let pipeline: SoftwarePlaybackPipeline
    let video: RecordingVideoSink
    let audio: RecordingAudioSink
    let events: EventLog

    /// - Parameter allowHardware: the decoder may open VideoToolbox (off by default: the CPU is the
    ///   one deterministic route, and a test that is about the hardware says so).
    init(live: LiveTuning?, clock: TickingClock? = nil, allowHardware: Bool = false) {
        video = RecordingVideoSink()
        audio = RecordingAudioSink()
        events = EventLog()
        let manual = ManualTiming()
        let timing = clock.map { SoftwarePlaybackPipeline.Timing.manual(manual, clock: $0) } ?? manual.timing
        pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: LockedTimeline(),
            allowHardwareDecode: allowHardware, live: live, timing: timing
        )
        let log = events
        pipeline.onLiveEvent = { log.record($0) }
    }

    /// The renderers play out what they hold and ask for more, `rounds` times.
    func playOn(rounds: Int) {
        pipeline.play()
        for _ in 0..<rounds {
            pipeline.waitForFeedQueue()
            video.playOut()
            audio.playOut()
        }
        pipeline.waitForFeedQueue()
    }

    /// The presentation time of the first picture the renderer was given.
    var firstPictureSeconds: Double? {
        video.enqueued.first.map { CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)) }
    }

    /// The error a `load` ends with, if it does.
    static func failure(of load: () throws -> Void) -> (any Error)? {
        do { try load() } catch { return error }
        return nil
    }
}

extension SoftwarePlaybackPipeline.Timing {
    /// A timing seam whose timers and sleeps are written down and never run (like
    /// `ManualTiming`'s) and whose clock is the given one.
    static func manual(_ manual: ManualTiming, clock: TickingClock) -> SoftwarePlaybackPipeline.Timing {
        var timing = manual.timing
        timing.now = clock.now
        return timing
    }
}

extension TransportStreamFixture {
    /// The stream with the parameter sets of some keyframes taken out: the SPS and the
    /// PPS of each of them become filler data (NAL type 12, which every decoder passes
    /// over) in place, so that the transport packets, the picture and every offset stay
    /// where they were. What a decoder - and the demuxer's analysis - sees of such a
    /// keyframe is an IDR picture that refers to parameter sets it was never given: the
    /// keyframe flag is set (the random-access indicator is untouched) and the bytes
    /// carry no SPS and no PPS.
    ///
    /// The fixture's keyframes hold both in the first transport packet of their PES
    /// (an access unit delimiter, the SPS, the PPS, then the picture), which is where
    /// this looks; a keyframe that does not is a finding, not a skip.
    ///
    /// - Parameter keyframes: which keyframes of this stream, counted from its start
    ///   (0 is the first one it holds); `nil` is every keyframe.
    func withoutParameterSets(inKeyframes keyframes: Set<Int>? = nil) throws -> TransportStreamFixture {
        var patched = bytes
        let starts = pesStarts(pid: Self.videoPID).filter(\.isKeyframe)
        if let keyframes {
            guard keyframes.allSatisfy({ $0 < starts.count }) else {
                throw Failure(description: "the stream holds \(starts.count) keyframes, not \(keyframes.sorted())")
            }
        }
        for (ordinal, start) in starts.enumerated() where keyframes?.contains(ordinal) ?? true {
            let end = (start.packet + 1) * Self.packetSize
            var cursor = try payloadOffset(ofPESStartingIn: start.packet)
            var taken = 0
            while cursor + 3 < end {
                guard bytes[cursor] == 0, bytes[cursor + 1] == 0, bytes[cursor + 2] == 1 else {
                    cursor += 1
                    continue
                }
                let type = bytes[cursor + 3] & 0x1F
                if type == 7 || type == 8 {
                    patched[cursor + 3] = (bytes[cursor + 3] & 0xE0) | 12
                    taken += 1
                }
                cursor += 3
            }
            guard taken == 2 else {
                throw Failure(description: "keyframe \(ordinal) holds \(taken) parameter sets in its first transport packet, not an SPS and a PPS")
            }
        }
        return try TransportStreamFixture(bytes: patched)
    }
}
