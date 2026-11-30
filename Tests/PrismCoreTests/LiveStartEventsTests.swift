import Testing
import Foundation
import AVFoundation
import CoreMedia
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// What a live start says about itself beyond its moments (`LiveEvent.firstAccessUnit`,
/// and the ones that follow in this suite): the numbers are those of the real packet
/// the decoder was given, so each expected value is **read from the same bytes by a
/// second, independent reader** (libavformat in the test, the scan on its output) and
/// not written down from what the fixture is believed to hold.
@Suite("Live start events", .serialized)
struct LiveStartEventsTests {

    // MARK: - Helpers

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    /// What a file's first video packet - or its first keyframe packet - is, read with
    /// libavformat on its own, and what the scan says about its bytes.
    private struct PacketFacts {
        let key: Bool
        let size: Int
        let summary: AccessUnitSummary?
    }

    private func firstVideoPacket(of url: URL, keyframeOnly: Bool) throws -> PacketFacts {
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&input, url.path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let stream = try #require(context.pointee.streams[Int(index)])
        let codec = SoftwarePlaybackPipeline.scanCodec(for: stream.pointee.codecpar.pointee.codec_id)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let allocated = try #require(packet)
        while av_read_frame(context, allocated) >= 0 {
            defer { av_packet_unref(allocated) }
            guard allocated.pointee.stream_index == index else { continue }
            let key = allocated.pointee.flags & AV_PKT_FLAG_KEY != 0
            if keyframeOnly, !key { continue }
            let size = Int(allocated.pointee.size)
            var summary: AccessUnitSummary?
            if let codec, let data = allocated.pointee.data {
                summary = AnnexBScan.summary(of: UnsafeBufferPointer(start: UnsafePointer(data), count: size), codec: codec)
            }
            return PacketFacts(key: key, size: size, summary: summary)
        }
        throw TransportStreamFixture.Failure(description: "no video packet in \(url.lastPathComponent)")
    }

    private struct FirstAccessUnit: Equatable {
        let key: Bool
        let idr: Bool
        let sps: Bool
        let pps: Bool
        let byteCount: Int
    }

    private func firstAccessUnits(_ events: EventLog) -> [FirstAccessUnit] {
        events.events.compactMap { event in
            guard case .firstAccessUnit(let key, let idr, let sps, let pps, let byteCount) = event else { return nil }
            return FirstAccessUnit(key: key, idr: idr, sps: sps, pps: pps, byteCount: byteCount)
        }
    }

    private func isFirstStartable(_ event: LiveEvent) -> Bool {
        if case .firstStartablePacket = event { return true }
        return false
    }

    private func isFirstAccessUnit(_ event: LiveEvent) -> Bool {
        if case .firstAccessUnit = event { return true }
        return false
    }

    // MARK: - The first access unit

    @Test("The first access unit is the keyframe packet the join starts on: what its bytes hold and its size, once")
    func testTheFirstAccessUnitIsTheKeyframePacketTheJoinStartsOn() throws {
        // A channel entered six pictures before its keyframe: the six are skipped, so the first packet
        // the decoder is given is the keyframe's.
        let join = try TransportStreamFixture.load().joined(picturesBeforeKeyframe: 6).stream
        let file = try join.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let expected = try firstVideoPacket(of: file, keyframeOnly: true)
        let scanned = try #require(expected.summary)
        // The precondition that makes the comparison say something: this keyframe holds an IDR picture,
        // so an event that reported nothing would differ from it.
        try #require(expected.key && scanned.hasIDR && scanned.isAnnexB)

        let rig = StartRig(live: LiveTuning())
        try rig.pipeline.load(url: file)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 6)

        let units = firstAccessUnits(rig.events)
        #expect(units == [FirstAccessUnit(
            key: true, idr: scanned.hasIDR, sps: scanned.hasSPS, pps: scanned.hasPPS, byteCount: expected.size
        )], "\(rig.events.events)")
        // Right behind the moment it is the same packet's: the first startable packet, then what it held.
        #expect(Array(rig.events.moments.prefix(2)) == [.firstStartablePacket, .blankedFirstAccessUnit])
        // The stream went on past its first packet and the event was not said again.
        #expect(rig.events.events.filter(isFirstAccessUnit).count == 1)
        #expect(rig.events.events.filter(isFirstStartable).count == 1)
    }

    @Test("A join that does not wait for a keyframe reports the very first packet, which is no keyframe, before the first startable one")
    func testTheFirstAccessUnitOfAJoinThatDoesNotSkipIsTheFirstPacket() throws {
        let join = try TransportStreamFixture.load().joined(picturesBeforeKeyframe: 6).stream
        let file = try join.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let first = try firstVideoPacket(of: file, keyframeOnly: false)
        let keyframe = try firstVideoPacket(of: file, keyframeOnly: true)
        // The two packets differ, or this test would not tell "the first" from "the first keyframe".
        try #require(!first.key && keyframe.key && first.size != keyframe.size)

        let rig = StartRig(live: LiveTuning(skipUndecodableBeforeFirstKeyframe: false))
        try rig.pipeline.load(url: file)
        defer { rig.pipeline.stop() }
        rig.playOn(rounds: 4)

        let units = firstAccessUnits(rig.events)
        #expect(units.count == 1)
        #expect(units.first?.key == false)
        #expect(units.first?.byteCount == first.size)
        #expect(units.first?.idr == (first.summary?.hasIDR ?? false))
        // It is the first packet of all, so it comes before the first startable one.
        let order = rig.events.moments.filter { isFirstAccessUnit($0) || isFirstStartable($0) }
        #expect(order == [.blankedFirstAccessUnit, .firstStartablePacket])
    }

    @Test("A source that is not Annex B H.264 or HEVC reports its first packet's size and key flag and no NAL units")
    func testTheFirstAccessUnitOfACodecWithNoNALUnitsSaysNoNALUnits() throws {
        let file = try fixture("vp9.webm")
        let expected = try firstVideoPacket(of: file, keyframeOnly: false)
        try #require(expected.summary == nil, "VP9 has no NAL units to scan")

        let rig = StartRig(live: LiveTuning())
        try rig.pipeline.load(url: file)
        defer { rig.pipeline.stop() }
        rig.pipeline.waitForFeedQueue()

        #expect(firstAccessUnits(rig.events) == [FirstAccessUnit(
            key: expected.key, idr: false, sps: false, pps: false, byteCount: expected.size
        )])
        #expect(expected.key, "the first packet of a WebM is a keyframe")
    }

    @Test("A film reports no first access unit, from the same bytes that a channel reports it for")
    func testAFilmReportsNoFirstAccessUnit() throws {
        let join = try TransportStreamFixture.load().joined(picturesBeforeKeyframe: 6).stream
        let file = try join.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let film = StartRig(live: nil)
        try film.pipeline.load(url: file)
        defer { film.pipeline.stop() }
        film.playOn(rounds: 4)
        try #require(!film.video.enqueued.isEmpty, "the film played")
        #expect(film.events.events.isEmpty, "a film was told \(film.events.events)")
    }
}
