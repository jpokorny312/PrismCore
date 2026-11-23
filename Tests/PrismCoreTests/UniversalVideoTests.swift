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
/// (`Frame`) for what no fixture is: a stream whose time base is coarse or whose
/// aspect ratio changes in the middle; and a packet no decoder can use, for the
/// hardware decoder that is given up on.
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
        /// What the bitstream says (`codecpar`, read from the sequence header): the
        /// pictures' own statement, for the sources where it differs from the container's.
        let bitstreamAspect: AVRational
        let width: Int
        let height: Int
    }

    /// `passContainerAspect: false` is a host that does not hand the decoder what the
    /// container says about the pixels, the way it was before there was a parameter for it.
    private func decode(
        _ name: String, deinterlace: Bool = false, allowHardware: Bool = false, limit: Int = .max,
        passContainerAspect: Bool = true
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
            sampleAspectRatio: passContainerAspect ? stream.pointee.sample_aspect_ratio : AVRational(num: 0, den: 1),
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
            bitstreamAspect: stream.pointee.codecpar.pointee.sample_aspect_ratio,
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
            codecpar: named, timeBase: timeBase, sampleAspectRatio: containerAspect,
            allowHardware: false, deinterlace: deinterlace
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

    // MARK: - The pixel aspect ratio

    /// How wide a pixel is as a picture says it, width : height.
    private struct Aspect: Equatable, CustomStringConvertible {
        let horizontal: Int
        let vertical: Int

        init(_ horizontal: Int, _ vertical: Int) {
            self.horizontal = horizontal
            self.vertical = vertical
        }

        /// A ratio as libavutil spells it, reduced; `nil` for one that says nothing (0:1).
        init?(reducing ratio: AVRational) {
            guard ratio.num > 0, ratio.den > 0 else { return nil }
            var (a, b) = (Int(ratio.num), Int(ratio.den))
            while b != 0 { (a, b) = (b, a % b) }
            self.init(Int(ratio.num) / a, Int(ratio.den) / a)
        }

        /// The dictionary CoreVideo and CoreMedia keep it in.
        init?(_ property: Any?, horizontalKey: CFString, verticalKey: CFString) {
            guard let dictionary = property as? [String: Any],
                  let horizontal = (dictionary[horizontalKey as String] as? NSNumber)?.intValue,
                  let vertical = (dictionary[verticalKey as String] as? NSNumber)?.intValue
            else { return nil }
            self.init(horizontal, vertical)
        }

        var isSquare: Bool { horizontal == vertical }
        var description: String { "\(horizontal):\(vertical)" }

        /// What a picture of this many pixels is shown as, wide over high.
        func displayRatio(width: Int, height: Int) -> Double {
            Double(width * horizontal) / Double(height * vertical)
        }
    }

    /// What the picture's pixel buffer says (`kCVImageBufferPixelAspectRatioKey`), `nil` when it says nothing.
    private func aspectOfBuffer(_ picture: CMSampleBuffer) -> Aspect? {
        guard let buffer = CMSampleBufferGetImageBuffer(picture) else { return nil }
        return Aspect(
            CVBufferCopyAttachment(buffer, kCVImageBufferPixelAspectRatioKey, nil),
            horizontalKey: kCVImageBufferPixelAspectRatioHorizontalSpacingKey,
            verticalKey: kCVImageBufferPixelAspectRatioVerticalSpacingKey
        )
    }

    /// What the picture's format description says: the place the display layer reads it from.
    private func aspectOfDescription(_ picture: CMSampleBuffer) -> Aspect? {
        guard let description = CMSampleBufferGetFormatDescription(picture) else { return nil }
        return Aspect(
            CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio),
            horizontalKey: kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing,
            verticalKey: kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing
        )
    }

    private func ratio(_ numerator: Int32, _ denominator: Int32) -> AVRational {
        AVRational(num: numerator, den: denominator)
    }

    @Test("An anamorphic picture carries its pixel aspect ratio: 720x576 at 64:45 is shown 16:9, on the CPU, on VideoToolbox and through the deinterlacer")
    func testAnAnamorphicPictureCarriesItsPixelAspectRatio() throws {
        // The fixture: PAL's 720x576 whose container says 64:45 (a 16:9 programme) and whose
        // H.264 says nothing of the kind. A decoder that reads the bitstream alone sees square pixels.
        let anamorphic = try decode("h264_anamorphic.mkv")
        #expect(anamorphic.width == 720 && anamorphic.height == 576)
        let wide = Aspect(64, 45)
        #expect(Aspect(reducing: anamorphic.containerAspect) == wide, "the fixture is not what the test is about: the container says \(anamorphic.containerAspect)")
        #expect(Aspect(reducing: anamorphic.bitstreamAspect)?.isSquare ?? true, "the bitstream of the fixture says \(anamorphic.bitstreamAspect)")
        #expect(anamorphic.route == .softwareCopy)
        #expect(anamorphic.frames.count > 10)
        for (index, picture) in anamorphic.frames.enumerated() {
            #expect(aspectOfBuffer(picture) == wide, "picture \(index): its buffer says \(String(describing: aspectOfBuffer(picture)))")
            #expect(aspectOfDescription(picture) == wide, "picture \(index): its description says \(String(describing: aspectOfDescription(picture)))")
        }
        // What that makes of the shape: 16:9, not the 5:4 of 720 by 576.
        let shown = wide.displayRatio(width: anamorphic.width, height: anamorphic.height)
        #expect(abs(shown - 16.0 / 9.0) < 0.001, "shown at \(shown)")

        // The counter-proof: the same fixture handed to a decoder that is not told what the
        // container says carries nothing — it is the container's word that makes the difference,
        // and the bitstream alone is a square-pixel picture.
        let unaware = try decode("h264_anamorphic.mkv", passContainerAspect: false)
        #expect(unaware.frames.count == anamorphic.frames.count)
        for picture in unaware.frames {
            #expect(aspectOfBuffer(picture) == nil && aspectOfDescription(picture) == nil)
        }

        // VideoToolbox, where this machine has it: the zero-copy buffer is the decoder's, and it
        // is stamped with what the bitstream says — 1:1, here, or nothing. The container's word has to
        // overwrite that, or the hardware route would show the 5:4 the software route does not.
        let hardware = try decode("h264_anamorphic.mkv", allowHardware: true)
        if hardware.route == .videoToolboxZeroCopy {
            #expect(hardware.frames.count == anamorphic.frames.count)
            for (index, picture) in hardware.frames.enumerated() {
                #expect(aspectOfBuffer(picture) == wide, "VideoToolbox picture \(index): its buffer says \(String(describing: aspectOfBuffer(picture)))")
                #expect(aspectOfDescription(picture) == wide, "VideoToolbox picture \(index): its description says \(String(describing: aspectOfDescription(picture)))")
            }
            let untold = try decode("h264_anamorphic.mkv", allowHardware: true, passContainerAspect: false)
            #expect(untold.route == .videoToolboxZeroCopy)
            for picture in untold.frames {
                // Without the container's word VideoToolbox's own statement stands: square.
                #expect(aspectOfBuffer(picture)?.isSquare ?? true, "VideoToolbox said \(String(describing: aspectOfBuffer(picture))) on its own")
            }
        }

        // Through the deinterlacer: a 16:9 PAL picture, interlaced, as a broadcast has it, with the
        // aspect ratio on the frames (a transport stream says nothing in its container).
        let decoder = try makeDecoder(timeBase: AVRational(num: 1, den: 25), deinterlace: true)
        defer { decoder.close() }
        var pictures: [CMSampleBuffer] = []
        for tick in 0..<6 {
            let frame = try Frame(width: 720, height: 576, pts: Int64(tick), duration: 1, sampleAspectRatio: ratio(64, 45), interlaced: true)
            try decoder.filterAndEmit(frame.pointer) { pictures.append($0) }
        }
        try decoder.decode(nil) { pictures.append($0) }
        #expect(pictures.count >= 10, "6 interlaced frames in: got \(pictures.count) pictures")
        for (index, picture) in pictures.enumerated() {
            #expect(aspectOfBuffer(picture) == wide, "deinterlaced picture \(index): its buffer says \(String(describing: aspectOfBuffer(picture)))")
            #expect(aspectOfDescription(picture) == wide, "deinterlaced picture \(index): its description says \(String(describing: aspectOfDescription(picture)))")
        }

        // Through the pipeline, which is what hands the decoder the container's word: the pictures its
        // video renderer is given are 16:9 too.
        let rendered = try picturesRendered(of: "h264_anamorphic.mkv")
        #expect(!rendered.isEmpty, "the pipeline gave its renderer no picture")
        for (index, picture) in rendered.enumerated() {
            #expect(aspectOfBuffer(picture) == wide, "rendered picture \(index): its buffer says \(String(describing: aspectOfBuffer(picture)))")
            #expect(aspectOfDescription(picture) == wide, "rendered picture \(index): its description says \(String(describing: aspectOfDescription(picture)))")
        }
    }

    /// What a pipeline on the CPU route gives its video renderer for a fixture, once it has loaded it and
    /// read as far as it reads before anything plays.
    private func picturesRendered(of name: String) throws -> [CMSampleBuffer] {
        let video = RecordingVideoSink()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: RecordingAudioSink(), timeline: RecordingTimeline(),
            allowHardwareDecode: false
        )
        try pipeline.load(url: try fixture(name))
        defer { pipeline.stop() }
        pipeline.waitForFeedQueue()
        return video.enqueued
    }

    @Test("A square-pixel picture carries no pixel aspect ratio: 1:1 and unknown, for a film, a deinterlaced stream and a frame made by hand")
    func testASquarePixelPictureCarriesNone() throws {
        // Real sources, which say 1:1 or nothing: a film, and an interlaced one through bwdif.
        let film = try decode("h264_aac.mkv")
        #expect(film.frames.count > 10)
        #expect(Aspect(reducing: film.containerAspect)?.isSquare ?? true, "the film's container says \(film.containerAspect)")
        #expect(Aspect(reducing: film.bitstreamAspect)?.isSquare ?? true, "the film's bitstream says \(film.bitstreamAspect)")
        let interlaced = try decode("h264_interlaced.mkv", deinterlace: true)
        #expect(interlaced.frames.count > 10)
        #expect(Aspect(reducing: interlaced.containerAspect)?.isSquare ?? true && Aspect(reducing: interlaced.bitstreamAspect)?.isSquare ?? true)
        for (index, picture) in (film.frames + interlaced.frames).enumerated() {
            #expect(aspectOfBuffer(picture) == nil, "picture \(index): its buffer says \(String(describing: aspectOfBuffer(picture)))")
            #expect(aspectOfDescription(picture) == nil, "picture \(index): its description says \(String(describing: aspectOfDescription(picture)))")
        }

        // Frames made by hand, in every spelling of "square" and of "nothing": 1:1, 4:4 (not reduced),
        // 0:1 (libavutil's unknown), 0:0 and a negative one. None may leave a trace; the decoder is the
        // same one in every case, so that a buffer the pool hands out again shows nothing left over.
        let decoder = try makeDecoder(timeBase: AVRational(num: 1, den: 25))
        defer { decoder.close() }
        for square in [ratio(1, 1), ratio(4, 4), ratio(0, 1), ratio(0, 0), ratio(-1, 1), ratio(1, 0)] {
            let frame = try Frame(width: 720, height: 576, pts: 0, duration: 1, sampleAspectRatio: square)
            let picture = try decoder.makeSampleBuffer(from: frame.pointer)
            #expect(aspectOfBuffer(picture) == nil, "a frame that says \(square.num):\(square.den) carries \(String(describing: aspectOfBuffer(picture)))")
            #expect(aspectOfDescription(picture) == nil, "a frame that says \(square.num):\(square.den) has a description that says \(String(describing: aspectOfDescription(picture)))")
        }

        // VideoToolbox, where this machine has it: a square film comes out as VideoToolbox made it —
        // 1:1 or nothing, and never a shape the film does not have.
        let hardware = try decode("h264_aac.mkv", allowHardware: true)
        if hardware.route == .videoToolboxZeroCopy {
            for picture in hardware.frames {
                #expect(aspectOfBuffer(picture)?.isSquare ?? true, "VideoToolbox picture's buffer: \(String(describing: aspectOfBuffer(picture)))")
                #expect(aspectOfDescription(picture)?.isSquare ?? true, "VideoToolbox picture's description: \(String(describing: aspectOfDescription(picture)))")
            }
        }

        // …and what the pipeline gives its renderer for a square film: nothing either.
        let rendered = try picturesRendered(of: "h264_aac.mkv")
        #expect(!rendered.isEmpty, "the pipeline gave its renderer no picture")
        for picture in rendered {
            #expect(aspectOfBuffer(picture) == nil && aspectOfDescription(picture) == nil)
        }

        // The counter-proof: a picture that is not square DOES show in these very readers — so that
        // "nothing" above is the picture's and not a reader that can see nothing.
        let wide = try Frame(width: 720, height: 576, pts: 0, duration: 1, sampleAspectRatio: ratio(64, 45))
        let anamorphic = try decoder.makeSampleBuffer(from: wide.pointer)
        #expect(aspectOfBuffer(anamorphic) == Aspect(64, 45) && aspectOfDescription(anamorphic) == Aspect(64, 45))
    }

    @Test("The pixel aspect ratio follows a change inside the stream, 4:3 to 16:9 and back, and a stream that does not change keeps one")
    func testTheAspectFollowsAChangeInsideTheStream() throws {
        // A channel that switches between a 4:3 programme and a 16:9 one in the frame of PAL, and then
        // to a picture that says nothing: 16:15 for four frames, 64:45 for four, 16:15 again, then 1:1.
        let steps: [(ratio: AVRational, aspect: Aspect?)] = [
            (ratio(16, 15), Aspect(16, 15)), (ratio(64, 45), Aspect(64, 45)),
            (ratio(16, 15), Aspect(16, 15)), (ratio(1, 1), nil),
        ]
        let decoder = try makeDecoder(timeBase: AVRational(num: 1, den: 25))
        defer { decoder.close() }
        var pictures: [(picture: CMSampleBuffer, expected: Aspect?)] = []
        var tick: Int64 = 0
        for step in steps {
            for _ in 0..<4 {
                let frame = try Frame(width: 720, height: 576, pts: tick, duration: 1, sampleAspectRatio: step.ratio)
                pictures.append((try decoder.makeSampleBuffer(from: frame.pointer), step.aspect))
                tick += 1
            }
        }
        for (index, entry) in pictures.enumerated() {
            #expect(aspectOfBuffer(entry.picture) == entry.expected, "picture \(index): its buffer says \(String(describing: aspectOfBuffer(entry.picture))), the stream says \(String(describing: entry.expected))")
            // The description is what the display layer reads: it must have changed with the buffer,
            // and not stayed what the first picture made it.
            #expect(aspectOfDescription(entry.picture) == entry.expected, "picture \(index): its description says \(String(describing: aspectOfDescription(entry.picture))), the stream says \(String(describing: entry.expected))")
        }

        // The counter-proof: a stream that does not change keeps what it has. One description for
        // all of its pictures — made once — and the same aspect on each.
        let steady = try makeDecoder(timeBase: AVRational(num: 1, den: 25))
        defer { steady.close() }
        var steadyPictures: [CMSampleBuffer] = []
        for tick in 0..<8 {
            let frame = try Frame(width: 720, height: 576, pts: Int64(tick), duration: 1, sampleAspectRatio: ratio(64, 45))
            steadyPictures.append(try steady.makeSampleBuffer(from: frame.pointer))
        }
        let first = try #require(CMSampleBufferGetFormatDescription(steadyPictures[0]))
        for picture in steadyPictures {
            #expect(aspectOfBuffer(picture) == Aspect(64, 45))
            #expect(CMSampleBufferGetFormatDescription(picture) === first, "an unchanged stream must keep its format description")
        }
        // …and a change is a new one: the picture after the 4:3 stretch has another.
        let before = try #require(CMSampleBufferGetFormatDescription(pictures[0].picture))
        let after = try #require(CMSampleBufferGetFormatDescription(pictures[4].picture))
        #expect(before !== after)

        // The pictures need not be alive when the next one comes: a buffer the pool hands out again
        // must not still carry the aspect ratio of the picture it was before. 16:9 first, then a
        // square picture, each let go of before the next is made.
        let recycling = try makeDecoder(timeBase: AVRational(num: 1, den: 25))
        defer { recycling.close() }
        var seen: [Aspect?] = []
        var buffers: [UnsafeMutableRawPointer] = []
        for (index, shape) in [ratio(64, 45), ratio(1, 1), ratio(16, 15), ratio(0, 1), ratio(64, 45), ratio(1, 1)].enumerated() {
            let frame = try Frame(width: 720, height: 576, pts: Int64(index), duration: 1, sampleAspectRatio: shape)
            let picture = try recycling.makeSampleBuffer(from: frame.pointer)
            seen.append(aspectOfBuffer(picture))
            if let buffer = CMSampleBufferGetImageBuffer(picture) { buffers.append(Unmanaged.passUnretained(buffer).toOpaque()) }
        }
        #expect(seen == [Aspect(64, 45), nil, Aspect(16, 15), nil, Aspect(64, 45), nil], "\(seen)")
        // The precondition of that: the pool really did hand the same buffer out again — measured: one
        // buffer for all six — or "nothing is left over" would be true of six fresh buffers.
        #expect(Set(buffers).count < buffers.count, "the pool gave out \(Set(buffers).count) buffers for \(buffers.count) pictures: nothing was recycled")

        // The change through the deinterlacer too: two pictures come out of each frame, each with
        // the aspect ratio of the frame it was made from — the first stretch 16:15, then 64:45.
        let deinterlacing = try makeDecoder(timeBase: AVRational(num: 1, den: 25), deinterlace: true)
        defer { deinterlacing.close() }
        var fields: [Aspect?] = []
        for tick in 0..<8 {
            let shape = tick < 4 ? ratio(16, 15) : ratio(64, 45)
            let frame = try Frame(width: 720, height: 576, pts: Int64(tick), duration: 1, sampleAspectRatio: shape, interlaced: true)
            try deinterlacing.filterAndEmit(frame.pointer) { fields.append(aspectOfBuffer($0)) }
        }
        try deinterlacing.decode(nil) { fields.append(aspectOfBuffer($0)) }
        #expect(fields.count >= 14 && fields.count <= 16, "8 frames in, 2 pictures each: got \(fields.count)")
        let narrow = fields.prefix { $0 == Aspect(16, 15) }.count
        #expect(narrow >= 6 && narrow <= 8, "the first stretch is 4 frames of 2 pictures: \(fields)")
        #expect(fields.dropFirst(narrow).allSatisfy { $0 == Aspect(64, 45) }, "after the change every picture is 16:9: \(fields)")
    }

    @Test("The container's word about the pixels comes first, the frame's second; a container that says 1:1 has spoken")
    func testTheContainerSaysFirstAndTheFrameWhenTheContainerDoesNot() throws {
        // The rule as a table: (container, frame) → what the picture carries.
        let table: [(container: AVRational, frame: AVRational, carries: Aspect?)] = [
            (ratio(64, 45), ratio(1, 1), Aspect(64, 45)),    // an anamorphic Matroska whose H.264 says square
            (ratio(64, 45), ratio(16, 15), Aspect(64, 45)),  // both speak: the container's
            (ratio(1024, 720), ratio(1, 1), Aspect(64, 45)), // reduced
            (ratio(0, 1), ratio(16, 15), Aspect(16, 15)),    // a transport stream: the container says nothing
            (ratio(0, 1), ratio(0, 1), nil),                 // nobody says
            (ratio(1, 1), ratio(16, 15), nil),               // the container says square, and that is its word
            (ratio(3, 3), ratio(16, 15), nil),
            (ratio(-1, 1), ratio(16, 15), Aspect(16, 15)),   // not a ratio: it said nothing
            (ratio(1, 0), ratio(16, 15), Aspect(16, 15)),
            (ratio(0, 1), ratio(1, 1), nil),
            (ratio(0, 1), ratio(32, 30), Aspect(16, 15)),    // reduced
        ]
        for row in table {
            let carried = SoftwareVideoDecoder.nonSquarePixelAspect(container: row.container, frame: row.frame)
            #expect(
                carried.map { Aspect($0.horizontal, $0.vertical) } == row.carries,
                "container \(row.container.num):\(row.container.den), frame \(row.frame.num):\(row.frame.den) → \(String(describing: carried))"
            )
        }

        // …and the same through the decoder, on a picture: the table's rows are the rule, this
        // is the rule being applied to what is shown.
        let decoder = try makeDecoder(timeBase: AVRational(num: 1, den: 25), containerAspect: ratio(64, 45))
        defer { decoder.close() }
        let frame = try Frame(width: 720, height: 576, pts: 0, duration: 1, sampleAspectRatio: ratio(1, 1))
        let picture = try decoder.makeSampleBuffer(from: frame.pointer)
        #expect(aspectOfBuffer(picture) == Aspect(64, 45))
        let square = try makeDecoder(timeBase: AVRational(num: 1, den: 25), containerAspect: ratio(1, 1))
        defer { square.close() }
        let squeezed = try Frame(width: 720, height: 576, pts: 0, duration: 1, sampleAspectRatio: ratio(16, 15))
        #expect(aspectOfBuffer(try square.makeSampleBuffer(from: squeezed.pointer)) == nil)
    }

    // MARK: - The fall back to the CPU

    /// The codes a decoder reported, in the order it reported them; written from the thread that feeds
    /// the decoder and read from the test's.
    private final class CodeLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Int32] = []
        func record(_ code: Int32) { lock.withLock { stored.append(code) } }
        var codes: [Int32] { lock.withLock { stored } }
    }

    /// A decoder on a fixture's first video stream, made the way the pipeline makes one. (The decoder
    /// keeps a copy of the parameters, so the demuxer they were read from is closed again.)
    private func fixtureDecoder(
        _ name: String, allowHardware: Bool, onHardwareFallback: (@Sendable (Int32) -> Void)? = nil
    ) throws -> SoftwareVideoDecoder {
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&input, try fixture(name).path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let stream = try #require(context.pointee.streams[Int(index)])
        return try SoftwareVideoDecoder(
            codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base,
            averageFrameRate: stream.pointee.avg_frame_rate, sampleAspectRatio: stream.pointee.sample_aspect_ratio,
            allowHardware: allowHardware, onHardwareFallback: onHardwareFallback
        )
    }

    /// A packet no H.264 decoder can use — 64 bytes of 0xFF — the way a hardware decode is made to fail.
    private func withBrokenPacket(_ body: (UnsafeMutablePointer<AVPacket>) throws -> Void) throws {
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let allocated = try #require(packet)
        try FFmpegError.check(av_new_packet(allocated, 64), "av_new_packet")
        memset(allocated.pointee.data, 0xFF, 64)
        try body(allocated)
    }

    /// The calls of `recoverFromHardwareFailure` in Swift source, `//` comments left out, each with what
    /// it is given and whether that is the code of the check right above it: `code: x`, where one of the
    /// three lines before the call compares that very `x` with 0 (`if sendResult < 0`). The definition
    /// is not a call. Found by looking at lines, which is all it knows of Swift.
    private func recoveryCalls(in source: String) -> [(argument: String, passesItsCode: Bool)] {
        let lines = source.components(separatedBy: "\n").map { line -> String in
            line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line
        }
        var calls: [(argument: String, passesItsCode: Bool)] = []
        for (index, line) in lines.enumerated() {
            guard let start = line.range(of: "recoverFromHardwareFailure("), !line.contains("func ") else { continue }
            let rest = line[start.upperBound...]
            let argument = rest.firstIndex(of: ")").map { String(rest[..<$0]) } ?? String(rest)
            var passes = false
            if argument.hasPrefix("code: ") {
                let name = argument.dropFirst("code: ".count).trimmingCharacters(in: .whitespaces)
                let above = lines[max(0, index - 3)..<index].joined(separator: "\n")
                passes = !name.isEmpty && above.contains("\(name) < 0")
            }
            calls.append((argument, passes))
        }
        return calls
    }

    @Test("The fall back to the CPU is reported with its code: by the decoder, by the pipeline (live only), and from every place that makes it")
    func testTheFallbackToTheCPUIsReportedWithItsCode() throws {
        // What the failing call returns for the broken packet: the library's "invalid data". (A CPU decoder
        // with frame threads takes the packet and says so later, if at all; one without them, and the
        // VideoToolbox route, say it at once - the live CPU pipeline below is such a one, and returns it too.)
        let invalidData = swift_AVERROR_INVALIDDATA()

        // The counter-proof of everything below: a decoder that is on the CPU from the start has nothing to
        // fall back from, and reports nothing, whatever it makes of the packet.
        let bare = CodeLog()
        let cpu = try fixtureDecoder("h264_aac.mkv", allowHardware: false, onHardwareFallback: { bare.record($0) })
        defer { cpu.close() }
        try withBrokenPacket { packet in
            _ = try? cpu.decode(packet, emit: { _ in })
            _ = try? cpu.decode(nil, emit: { _ in })
        }
        #expect(bare.codes.isEmpty, "a decoder that was never on the hardware reported \(bare.codes)")

        // --- The decoder, with a hardware decode that fails (where this machine has VideoToolbox to fail) ---
        let told = CodeLog()
        let hardware = try fixtureDecoder("h264_aac.mkv", allowHardware: true, onHardwareFallback: { told.record($0) })
        defer { hardware.close() }
        if hardware.route == .videoToolboxZeroCopy {
            #expect(told.codes.isEmpty, "nothing has failed yet")
            try withBrokenPacket { packet in
                try hardware.decode(packet, emit: { _ in })
                #expect(hardware.route == .softwareCopy, "the broken packet did not fail the hardware decode: no fallback was made")
                // Once, and with the code the failing call returned.
                #expect(told.codes == [invalidData], "told \(told.codes), the failing call returns \(invalidData)")
                // The latch is as it was: the decoder stays on the CPU, and a failure there is not a fall
                // back, so it reports nothing more, whether it is an error or not.
                _ = try? hardware.decode(packet, emit: { _ in })
                _ = try? hardware.decode(nil, emit: { _ in })
                #expect(hardware.route == .softwareCopy)
                #expect(told.codes == [invalidData], "a failure on the CPU reported again: \(told.codes)")
            }

            // The seam itself, with a code that is nobody's but the test's: whatever it is given is what
            // it tells, once — and when it tells, the CPU decoder is already open: the callback reads
            // the decoder's route, which a report made before the reopen would find still on the hardware.
            final class Hearing: @unchecked Sendable {
                private let lock = NSLock()
                private var stored: [(code: Int32, route: String)] = []
                var decoder: SoftwareVideoDecoder?
                func hear(_ code: Int32) {
                    let route = decoder?.routeDescription ?? "no decoder"
                    lock.withLock { stored.append((code, route)) }
                }
                var heard: [(code: Int32, route: String)] { lock.withLock { stored } }
            }
            let hearing = Hearing()
            let seam = try fixtureDecoder("h264_aac.mkv", allowHardware: true, onHardwareFallback: { hearing.hear($0) })
            hearing.decoder = seam
            defer { seam.close() }
            #expect(seam.route == .videoToolboxZeroCopy)
            let sentinel: Int32 = -559_038_737
            #expect(try seam.recoverFromHardwareFailure(code: sentinel))
            #expect(hearing.heard.map(\.code) == [sentinel], "the seam told \(hearing.heard)")
            let routeWhenTold = hearing.heard.first?.route ?? ""
            #expect(routeWhenTold.contains("libavcodec") && !routeWhenTold.contains("videotoolbox"), "told while the decoder was still \(routeWhenTold)")
            #expect(seam.route == .softwareCopy)
            // …and the latch holds: a decoder that has given up has nothing more to give up.
            #expect(try seam.recoverFromHardwareFailure(code: sentinel) == false)
            #expect(hearing.heard.count == 1)
        }
        // A decoder on the CPU from the start, through the seam: not a fallback, nothing said.
        #expect(try cpu.recoverFromHardwareFailure(code: -1) == false)
        #expect(bare.codes.isEmpty)

        // --- The pipeline: the event comes out of `onLiveEvent`, for a live source only ---
        /// - Parameter probe: when given, the callback reads the pipeline from another thread, as a
        ///   host's callback may, each time it is told about a fall back: a pipeline that told it while
        ///   it held one of its locks would leave that thread waiting (`CallbackProbe`).
        func load(
            live: LiveTuning?, hardware: Bool, _ events: EventLog, probe: CallbackProbe? = nil
        ) throws -> SoftwarePlaybackPipeline {
            let pipeline = SoftwarePlaybackPipeline(
                videoSink: RecordingVideoSink(), audioSink: RecordingAudioSink(), timeline: RecordingTimeline(),
                allowHardwareDecode: hardware, live: live
            )
            pipeline.onLiveEvent = { [weak pipeline] event in
                events.record(event)
                guard let probe, case .decoderFellBackToCPU = event, let pipeline else { return }
                probe.read {
                    _ = pipeline.state
                    _ = pipeline.skippedPackets
                    _ = pipeline.pendingVideoBytes
                    _ = pipeline.decodedFootprint
                    _ = pipeline.startGateForTesting?.snapshot
                }
            }
            try pipeline.load(url: try fixture("h264_aac.mkv"))
            pipeline.waitForFeedQueue()
            return pipeline
        }
        func fallbacks(_ events: EventLog) -> [LiveEvent] {
            events.events.filter { if case .decoderFellBackToCPU = $0 { return true } else { return false } }
        }

        let liveEvents = EventLog()
        let hostReads = CallbackProbe()
        let channel = try load(live: LiveTuning(), hardware: true, liveEvents, probe: hostReads)
        defer { channel.stop() }
        if channel.routeDescription.contains("videotoolbox") {
            try withBrokenPacket { packet in
                let delivered = try channel.decodeVideoPacketForTesting(packet)
                #expect(delivered, "the pipeline has no video decoder")
            }
            #expect(fallbacks(liveEvents) == [.decoderFellBackToCPU(code: invalidData)], "\(liveEvents.events)")
            // Told under no lock of the pipeline: the host's reads of it, from another thread, came back.
            #expect(hostReads.outcomes == [true], "the pipeline's state could not be read from the callback: \(hostReads.outcomes)")
            #expect(channel.routeDescription.contains("videotoolbox") == false, "\(channel.routeDescription)")

            // The same source as a film: the decoder falls back all the same — it is the same decoder —
            // and nobody is told, because a film has no events at all.
            let filmEvents = EventLog()
            let film = try load(live: nil, hardware: true, filmEvents)
            defer { film.stop() }
            #expect(film.routeDescription.contains("videotoolbox"), "the film did not start on the hardware: \(film.routeDescription)")
            try withBrokenPacket { packet in
                let delivered = try film.decodeVideoPacketForTesting(packet)
                #expect(delivered, "the film has no video decoder")
            }
            #expect(film.routeDescription.contains("videotoolbox") == false, "the film's decoder did not fall back: \(film.routeDescription)")
            #expect(filmEvents.events.isEmpty, "a film was told \(filmEvents.events)")
        }
        // A live source on the CPU has no hardware to give up: its broken packet is an error, with no event.
        let cpuEvents = EventLog()
        let onTheCPU = try load(live: LiveTuning(), hardware: false, cpuEvents)
        defer { onTheCPU.stop() }
        try withBrokenPacket { packet in
            do { _ = try onTheCPU.decodeVideoPacketForTesting(packet); Issue.record("the CPU pipeline took a packet of 0xFF") }
            catch let error as FFmpegError { #expect(error.code == invalidData) }
        }
        #expect(fallbacks(cpuEvents).isEmpty, "\(cpuEvents.events)")

        // --- Every place that makes the fall back says why: the source is read, because the three calls
        // are three places a failing call can be, and a test cannot make each of them fail on its own ---
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/PrismCore/Software/SoftwareVideoDecoder.swift"), encoding: .utf8
        )
        let calls = recoveryCalls(in: source)
        #expect(calls.count == 3, "the decoder has \(calls.count) places that recover from a hardware failure, the scan expects send, receive and the end of the stream: \(calls)")
        for call in calls {
            #expect(call.passesItsCode, "a recovery without the code of the call that failed: recoverFromHardwareFailure(\(call.argument))")
        }
        #expect(source.contains("func recoverFromHardwareFailure(code: Int32)"), "the code must be a required argument, or a call can leave it out")
        // The control: the same scan finds each way of getting it wrong — and is not fooled by a comment.
        let none = "    if result < 0 {\n        if try recoverFromHardwareFailure() { return }\n    }"
        let constant = "    if result < 0 {\n        if try recoverFromHardwareFailure(code: 0) { return }\n    }"
        let other = "    if sendResult < 0 {\n        if try recoverFromHardwareFailure(code: result) { return }\n    }"
        let unchecked = "    let result = avcodec_receive_frame(context, frame)\n    if try recoverFromHardwareFailure(code: result) { return }"
        let right = "    if result < 0 {\n        if try recoverFromHardwareFailure(code: result) { return }\n    }"
        let hiding = "    if result < 0 {\n        if try recoverFromHardwareFailure() { return } // recoverFromHardwareFailure(code: result)\n    }"
        #expect(recoveryCalls(in: none).map(\.passesItsCode) == [false])
        #expect(recoveryCalls(in: constant).map(\.passesItsCode) == [false])
        #expect(recoveryCalls(in: other).map(\.passesItsCode) == [false])
        #expect(recoveryCalls(in: unchecked).map(\.passesItsCode) == [false])
        #expect(recoveryCalls(in: right).map(\.passesItsCode) == [true])
        #expect(recoveryCalls(in: hiding).map(\.passesItsCode) == [false], "a call with no code must not hide behind a comment that has one")
    }
}
