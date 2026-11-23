import Testing
import Foundation
import CoreMedia
import CoreVideo
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// Three things the software video path gets wrong, or does not say, for **every**
/// source and not for a live one: when a deinterlaced picture is shown, how wide
/// its pixels are, and that the hardware decoder was given up. Nothing here has a
/// `live` switch — a film is as much the subject as a channel — so what must *not*
/// change is pinned next to what must: a source with no field order, with square
/// pixels, or that never leaves VideoToolbox, is the source it was.
///
/// The sources are the committed fixtures (`h264_interlaced.mkv`,
/// `h264_flagged_progressive.mkv`, `h264_anamorphic.mkv`, …) read through
/// `SoftwareVideoDecoder` the way the pipeline reads them, and frames made by hand
/// (`makeFrame`) for what no fixture is: a stream whose time base is coarse, whose
/// aspect ratio changes in the middle, or whose decoder is given up on.
@Suite("Universal video: time base, pixel aspect ratio, fallback", .serialized)
struct UniversalVideoTests {

    // MARK: - Helpers

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    /// A fixture's first video stream, read packet by packet through a decoder made
    /// the way the pipeline makes one.
    private struct Decoded {
        /// The presentation time of every video packet, ascending, on the stream's
        /// own time base: what the pictures are stamped with before anything is done
        /// to them.
        let packetTimes: [CMTime]
        let frames: [CMSampleBuffer]
        let route: SoftwareVideoDecoder.PixelRoute
        /// What the container says about the pixels (`AVStream.sample_aspect_ratio`).
        let containerAspect: AVRational
        let width: Int
        let height: Int
    }

    private func decode(
        _ name: String, deinterlace: Bool = false, allowHardware: Bool = false, limit: Int = .max
    ) throws -> Decoded {
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&input, try fixture(name).path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let stream = try #require(context.pointee.streams[Int(index)])
        let timeBase = stream.pointee.time_base

        let decoder = try SoftwareVideoDecoder(
            codecpar: stream.pointee.codecpar, timeBase: timeBase,
            averageFrameRate: stream.pointee.avg_frame_rate,
            allowHardware: allowHardware, deinterlace: deinterlace
        )
        defer { decoder.close() }

        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let allocated = try #require(packet)
        var frames: [CMSampleBuffer] = []
        var packetTimes: [CMTime] = []
        while frames.count < limit {
            let result = av_read_frame(context, allocated)
            if result == swift_AVERROR_EOF() {
                try decoder.decode(nil) { frames.append($0) }
                break
            }
            try FFmpegError.check(result, "av_read_frame")
            defer { av_packet_unref(allocated) }
            guard Int32(allocated.pointee.stream_index) == index else { continue }
            packetTimes.append(CMTime(
                value: allocated.pointee.pts * Int64(timeBase.num), timescale: CMTimeScale(timeBase.den)
            ))
            try decoder.decode(allocated) { frames.append($0) }
        }
        return Decoded(
            packetTimes: packetTimes.sorted(), frames: frames, route: decoder.route,
            containerAspect: stream.pointee.sample_aspect_ratio,
            width: Int(stream.pointee.codecpar.pointee.width), height: Int(stream.pointee.codecpar.pointee.height)
        )
    }

    /// An H.264 decoder on parameters that do no more than name the codec and a
    /// size, on the given time base: it is opened and never sent a packet, because
    /// what the test hands it are frames made by hand. The decoder copies the
    /// parameters, so they need not outlive the call.
    private func makeDecoder(
        timeBase: AVRational, width: Int32 = 720, height: Int32 = 576, deinterlace: Bool = false,
        containerAspect: AVRational = AVRational(num: 0, den: 1)
    ) throws -> SoftwareVideoDecoder {
        var parameters = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&parameters) }
        let named = try #require(parameters)
        named.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        named.pointee.codec_id = AV_CODEC_ID_H264
        named.pointee.width = width
        named.pointee.height = height
        return try SoftwareVideoDecoder(
            codecpar: named, timeBase: timeBase, allowHardware: false, deinterlace: deinterlace
        )
    }

    /// A decoded frame as libavcodec hands it over, made by hand: planar 4:2:0, grey,
    /// with the timestamp, the duration, the aspect ratio and the field flags a test
    /// chooses. Freed with its owner.
    private final class Frame {
        let pointer: UnsafeMutablePointer<AVFrame>

        init(
            width: Int32, height: Int32, pts: Int64, duration: Int64 = 0,
            sampleAspectRatio: AVRational = AVRational(num: 0, den: 1), interlaced: Bool = false
        ) throws {
            guard let frame = av_frame_alloc() else { throw FFmpegError(code: -1, operation: "av_frame_alloc") }
            pointer = frame
            frame.pointee.format = AV_PIX_FMT_YUV420P.rawValue
            frame.pointee.width = width
            frame.pointee.height = height
            try FFmpegError.check(av_frame_get_buffer(frame, 0), "av_frame_get_buffer")
            memset(frame.pointee.data.0, 0x80, Int(frame.pointee.linesize.0) * Int(height))
            memset(frame.pointee.data.1, 0x80, Int(frame.pointee.linesize.1) * Int(height) / 2)
            memset(frame.pointee.data.2, 0x80, Int(frame.pointee.linesize.2) * Int(height) / 2)
            frame.pointee.pts = pts
            frame.pointee.duration = duration
            frame.pointee.sample_aspect_ratio = sampleAspectRatio
            if interlaced {
                // AV_FRAME_FLAG_INTERLACED (1 << 3) and AV_FRAME_FLAG_TOP_FIELD_FIRST (1 << 4):
                // macros Swift does not import.
                frame.pointee.flags |= (1 << 3) | (1 << 4)
            }
        }

        deinit {
            var frame: UnsafeMutablePointer<AVFrame>? = pointer
            av_frame_free(&frame)
        }
    }

    // MARK: - bwdif's time base

    @Test("A deinterlaced picture is stamped with the stream's time, not twice as late: the stream's timestamps survive bwdif")
    func testDeinterlacedFramesKeepTheStreamsTimeBase() throws {
        // The fixture: 75 coded frames at 25 fps in a Matroska of 1/1000, declared and
        // verified interlaced. Through bwdif every frame becomes two (a field each);
        // the first is shown at the packet's time, the second half a frame later.
        let interlaced = try decode("h264_interlaced.mkv", deinterlace: true)
        let frames = interlaced.packetTimes.count
        #expect(frames > 60, "the fixture should carry ~75 coded frames, got \(frames)")
        #expect(interlaced.frames.count >= frames * 2 - 2 && interlaced.frames.count <= frames * 2)

        let frameDuration = CMTime(value: 40, timescale: 1000)
        let field = CMTime(value: 20, timescale: 1000)
        for (index, picture) in interlaced.frames.enumerated() {
            let expected = interlaced.packetTimes[index / 2] + (index % 2 == 0 ? .zero : field)
            let time = CMSampleBufferGetPresentationTimeStamp(picture)
            #expect(
                CMTimeCompare(time, expected) == 0,
                "picture \(index) is shown at \(time.seconds) s, its frame's time says \(expected.seconds) s"
            )
            // A field lasts half a frame: the duration is in the same time base.
            let duration = CMSampleBufferGetDuration(picture)
            #expect(CMTimeCompare(duration, field) == 0, "picture \(index) lasts \(duration.seconds) s")
        }
        // The bug in one number: the last picture was shown at twice the stream's end.
        let end = try #require(interlaced.packetTimes.last)
        let last = try #require(interlaced.frames.last.map { CMSampleBufferGetPresentationTimeStamp($0) })
        #expect(last < end + frameDuration, "the last picture is shown at \(last.seconds) s, the stream ends at \(end.seconds) s")

        // The counter-proofs: a progressive stream is the stream it was. One that is
        // merely DECLARED interlaced (`tt`, every coded frame progressive) goes through the
        // same graph, which passes its frames on one for one — and doubled their
        // timestamps just the same — and one that never meets the filter is not touched.
        let flagged = try decode("h264_flagged_progressive.mkv", deinterlace: true)
        #expect(flagged.frames.count == flagged.packetTimes.count, "progressive frames must pass 1:1")
        for (index, picture) in flagged.frames.enumerated() {
            let time = CMSampleBufferGetPresentationTimeStamp(picture)
            #expect(
                CMTimeCompare(time, flagged.packetTimes[index]) == 0,
                "progressive picture \(index) is shown at \(time.seconds) s, its packet's time is \(flagged.packetTimes[index].seconds) s"
            )
        }
        // Never through the filter: the very `CMTime` of the packet, value and time scale —
        // what a film that is not interlaced was stamped with before this existed.
        let progressive = try decode("h264_aac.mkv", deinterlace: false)
        #expect(progressive.frames.count == progressive.packetTimes.count)
        for (index, picture) in progressive.frames.enumerated() {
            let time = CMSampleBufferGetPresentationTimeStamp(picture)
            #expect(time.value == progressive.packetTimes[index].value && time.timescale == progressive.packetTimes[index].timescale)
        }
    }

    @Test("A coarse stream time base keeps the second field where it is: half a tick, not the next frame's time")
    func testTheSecondFieldOfAFrameInACoarseTimeBaseIsNotRoundedOntoTheNextFrame() throws {
        // 1/25, the time base of an interlaced MXF or AVI: a frame is one tick, so the
        // second field is half a tick. Timestamps made whole ticks of the stream's base
        // would put it on the next frame's first field — two pictures at one time.
        let decoder = try makeDecoder(timeBase: AVRational(num: 1, den: 25), deinterlace: true)
        defer { decoder.close() }
        var pictures: [CMSampleBuffer] = []
        for tick in 0..<8 {
            let frame = try Frame(width: 64, height: 48, pts: Int64(tick), duration: 1, interlaced: true)
            try decoder.filterAndEmit(frame.pointer) { pictures.append($0) }
        }
        try decoder.decode(nil) { pictures.append($0) }

        #expect(pictures.count >= 14 && pictures.count <= 16, "8 frames in, 2 pictures each: got \(pictures.count)")
        for (index, picture) in pictures.enumerated() {
            let time = CMSampleBufferGetPresentationTimeStamp(picture)
            #expect(
                CMTimeCompare(time, CMTime(value: CMTimeValue(index), timescale: 50)) == 0,
                "picture \(index) is shown at \(time.seconds) s, a field-rate stream puts it at \(Double(index) / 50) s"
            )
            // A field lasts half a frame (1/50 s), in the same base as the time.
            #expect(CMTimeCompare(CMSampleBufferGetDuration(picture), CMTime(value: 1, timescale: 50)) == 0)
        }
    }
}
