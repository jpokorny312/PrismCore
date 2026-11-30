import Foundation
import CoreMedia
import CoreVideo
import Libavcodec
import Libavfilter
import Libavformat
import Libavutil

/// One video elementary stream, decoded with libavcodec into `CMSampleBuffer`s
/// carrying `CVPixelBuffer`s — the input `AVSampleBufferDisplayLayer` takes.
///
/// This is phase 7's reason to exist: VP9/VP8, MPEG-2, MPEG-4 ASP, VC-1 and
/// interlaced H.264 cannot ride AVPlayer's HLS-fMP4 pipeline (AVPlayer parses
/// `vp09` in a CODECS attribute and simply stops fetching; the legacy codecs
/// aren't in Apple's HLS authoring spec at all), so PrismCore has to render
/// them itself.
///
/// **Where the pixels come from, in order of preference:**
///
/// 1. **VideoToolbox hwaccel — zero copy.** MPVKit's FFmpeg is built with the
///    `videotoolbox` hwaccel for vp9/mpeg2video/mpeg4/h264/hevc (see
///    `SoftwareDecoderAvailability`). Selecting `AV_PIX_FMT_VIDEOTOOLBOX` in
///    `get_format` makes VideoToolbox do the decode and hand back frames whose
///    `data[3]` *is* a `CVPixelBuffer` — NV12 (or P010 for 10-bit) allocated by
///    VideoToolbox, IOSurface-backed, ready for the layer. We retain it and
///    touch no pixels. Note what this means for the phase's own name: VP9 on
///    this path is hardware-decoded, it is only *routed* as "software" because
///    AVPlayer won't take the container.
/// 2. **CPU decode + `PixelBufferTransfer`.** For codecs with no hwaccel (VC-1,
///    VP8, AV1 via libdav1d) or when hardware open/decode fails, libavcodec
///    decodes to planar YUV and one conversion copy per frame lands it in a
///    pooled `CVPixelBuffer`. See that type for why the copy is unavoidable
///    there and what the zero-copy variant would cost.
///
/// The hardware attempt is *provisional*: `avcodec_open2` succeeding proves
/// nothing about a particular clip (VideoToolbox rejects unsupported profiles,
/// odd dimensions, and some 4:2:2 sources only when the first frame arrives).
/// So a hardware failure inside the decode loop reopens the codec on the CPU
/// path and replays from the next keyframe rather than failing the session —
/// falling back is the whole point of having two paths.
///
/// Timestamps are the stream's own, rescaled to `CMTime` on the stream time
/// base: the pipeline's synchronizer is the master clock and both renderers
/// must be on one timeline, so a zero-based video axis is not an option. A
/// frame that went through the deinterlacer is the one exception to "on the
/// stream time base", and only in the unit: it is read in the time base the
/// filter stamped it in (`filteredTimeBase`), which lands on the same axis.
final class SoftwareVideoDecoder {

    enum Failure: Error, CustomStringConvertible {
        case decoderUnavailable(String)
        case allocationFailed(String)
        case formatDescriptionFailed(OSStatus)
        case sampleBufferCreationFailed(OSStatus)

        var description: String {
            switch self {
            case .decoderUnavailable(let name):
                return "FFmpeg build has no decoder for \(name)"
            case .allocationFailed(let what):
                return "\(what) allocation failed"
            case .formatDescriptionFailed(let status):
                return "CMVideoFormatDescriptionCreateForImageBuffer failed (\(status))"
            case .sampleBufferCreationFailed(let status):
                return "CMSampleBufferCreateReadyWithImageBuffer failed (\(status))"
            }
        }
    }

    /// How the frames reaching `emit` were produced. Diagnostics, and the
    /// answer to "is this clip actually costing us CPU".
    enum PixelRoute: String, Equatable {
        /// VideoToolbox allocated the `CVPixelBuffer`; no pixel was copied.
        case videoToolboxZeroCopy
        /// libavcodec decoded on the CPU; one conversion copy per frame.
        case softwareCopy
    }

    typealias Emit = (CMSampleBuffer) throws -> Void

    /// Carries the desired hardware pixel format into the C `get_format`
    /// callback (which cannot capture) and the decision back out.
    ///
    /// Reference-typed and owned by the decoder: the callback reads it through
    /// `AVCodecContext.opaque`, which FFmpeg reserves for exactly this and
    /// never touches itself.
    private final class FormatSelection {
        let hardwareFormat: AVPixelFormat

        init(hardwareFormat: AVPixelFormat) {
            self.hardwareFormat = hardwareFormat
        }
    }

    // MARK: - State

    private let codecID: AVCodecID
    private let codecName: String
    private let timeBase: AVRational
    /// What the container says about the shape of a pixel
    /// (`AVStream.sample_aspect_ratio`: Matroska's display size, MP4's `pasp`);
    /// 0:1 when it says nothing. It outranks the bitstream's own statement
    /// (`nonSquarePixelAspect`).
    private let containerAspectRatio: AVRational
    /// Fallback frame duration for containers that don't stamp one (MPEG-2 in
    /// TS, most VC-1). The display layer tolerates an invalid duration, but the
    /// synchronizer's stall detection reads better with a real one.
    private let nominalFrameDuration: CMTime
    private let allowHardware: Bool
    /// A live source's decoder settings (`LiveTuning`); `nil` is a film, whose
    /// codec context is configured exactly as it always was.
    private let live: LiveTuning?
    /// Told, with libavcodec's error code, that the hardware decoder was given
    /// up on and the stream goes on in software (`recoverFromHardwareFailure`).
    /// A `let` set at the init and never changed, so that reading it from the
    /// feed queue takes no lock and nothing can race it; `nil` for a decoder
    /// whose owner has no use for the news (a film, or a test).
    private let onHardwareFallback: (@Sendable (Int32) -> Void)?
    /// Told, with libavcodec's error code, that VideoToolbox failed on the first
    /// picture and was **opened once more** (`recoverFromHardwareFailure`). Same rules
    /// as `onHardwareFallback`; `nil` for a film.
    private let onHardwareRetry: (@Sendable (Int32) -> Void)?
    /// Asked, on the feed queue, whether a retry of VideoToolbox still fits the host's
    /// start budget (`LiveStartBudget.allowsHardwareRetry`); `nil` asks nobody and
    /// allows it. Only asked for a live source's decoder that failed before its
    /// first picture.
    private let mayRetryHardware: (@Sendable () -> Bool)?
    /// Told, once, the name of the first picture's pixel format when the decoder was
    /// **opened with VideoToolbox** and that picture came in software
    /// (`refusalName`): libavcodec's `get_format` falls back to the software format
    /// without an error when the hardware cannot be set up for a stream, so no
    /// fallback is ever reported and the route silently becomes the CPU's. Called on
    /// the thread that feeds the decoder, while the first picture is handled and
    /// before it is emitted, under no lock of the decoder's; `nil` for a film.
    private let onHardwareRefused: (@Sendable (String) -> Void)?

    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var hardwareDeviceContext: UnsafeMutablePointer<AVBufferRef>?
    private var formatSelection: FormatSelection?
    private var frame: UnsafeMutablePointer<AVFrame>?

    private var transfer: PixelBufferTransfer?
    private var formatDescription: CMVideoFormatDescription?

    /// Whether decoded frames pass through a deinterlacer before they become
    /// sample buffers — and, when they do, which one (see `gpuDeinterlaceName`).
    /// Set at the init; a live source's decoder is turned on by the stream's own SPS
    /// (`routeForInterlacedCoding`), before its first picture.
    private(set) var wantsDeinterlace: Bool

    /// The VideoToolbox deinterlacer, when this FFmpeg build carries it.
    ///
    /// It changes what deinterlacing *costs*. `bwdif` reads planar YUV, so
    /// asking for it means abandoning hardware decode entirely and paying a
    /// CPU decode plus a CPU filter — on an Apple TV, for interlaced broadcast
    /// content, that is the worst combination available. `yadif_videotoolbox`
    /// filters the VideoToolbox frames the decoder already produced, so the
    /// zero-copy route survives deinterlacing.
    ///
    /// Resolved once, at runtime, because it is a property of the *build*: a
    /// host on an FFmpeg without it (the filter needs Metal, which is a
    /// separate Xcode component and easy to build without) still gets working
    /// deinterlacing, just on the CPU route as before.
    static let gpuDeinterlaceName: String? =
        avfilter_get_by_name("yadif_videotoolbox") != nil ? "yadif_videotoolbox" : nil
    /// Built lazily from the first decoded frame — the graph needs the real
    /// pixel format, dimensions and SAR, which only a frame knows.
    private var filterGraph: UnsafeMutablePointer<AVFilterGraph>?
    private var filterSource: UnsafeMutablePointer<AVFilterContext>?
    private var filterSink: UnsafeMutablePointer<AVFilterContext>?
    private var filteredFrame: UnsafeMutablePointer<AVFrame>?

    /// Kept so a hardware failure can rebuild the context in software mode.
    /// Optional only because `avcodec_parameters_free` takes a double pointer.
    private var codecParameters: UnsafeMutablePointer<AVCodecParameters>?

    private(set) var route: PixelRoute = .softwareCopy
    /// Latched once the hardware attempt has been abandoned, so a
    /// re-open never tries it again for this stream.
    private var hardwareAbandoned = false
    /// How often VideoToolbox has been opened again after it failed on the first
    /// picture: at most once per decoder (`recoverFromHardwareFailure`).
    private var hardwareRetries = 0
    /// A picture has come out of the decoder: what separates a hardware decode that
    /// failed **on the first picture** (worth one more try, and a join of its own)
    /// from one that failed in the middle of a stream that was playing.
    private var producedPicture = false
    /// Live only: the decoder was reopened after a hardware failure, so it has never
    /// seen this stream's parameter sets or a keyframe of it, and the packet that
    /// failed is gone. The owner starts the join again at the next keyframe
    /// (`consumeRejoin`). Never set for a film, whose reopened decoder is simply fed on.
    private(set) var needsRejoin = false
    /// The codec context in use was opened with VideoToolbox attached (the device was
    /// made and the `get_format` hook is in): what a first picture in software is a
    /// refusal of. Set by every open, so a reopen on the CPU clears it.
    private var openedWithHardware = false
    /// The first picture has been looked at (`noteFirstPicture`): once per decoder.
    private var noticedFirstPicture = false
    /// What the first picture the decoder produced says about its fields and its size,
    /// read off the decoded frame before anything is done with it. `nil` until a
    /// picture has come out, and always `nil` for a film (nothing reads it there).
    private(set) var firstPicture: FirstPictureFacts?

    /// The live suffix of `routeDescription` (`" [low delay, 2 slice threads]"`),
    /// as a string made once per open of the codec context and read from any
    /// thread under `descriptionLock` — see `liveDescription` for why it is not
    /// read off the context when asked. Empty for a film, before the first open,
    /// after `close()` and while a reopen has no context.
    private let descriptionLock = NSLock()
    private var storedLiveDescription = ""

    /// Human-readable route, e.g. `"vp9 → videotoolbox (zero-copy)"`.
    var routeDescription: String {
        let deinterlacer = wantsDeinterlace
            ? " + \(Self.gpuDeinterlaceName ?? "bwdif")"
            : ""
        switch route {
        case .videoToolboxZeroCopy:
            return "\(codecName) → videotoolbox (zero-copy)\(deinterlacer)\(liveDescription)"
        case .softwareCopy:
            return "\(codecName) → libavcodec (CPU, one conversion copy per frame)\(deinterlacer)\(liveDescription)"
        }
    }

    /// What the open codec context is set to, read back **from the context** —
    /// not from the configuration — so it says what the decoder is doing and
    /// not what it was asked to: whether it decodes without reorder delay, and
    /// the threading that is actually active (`activeThreadType` is
    /// `FF_THREAD_FRAME` or `FF_THREAD_SLICE`, or 0 for a single thread).
    /// `nil` before the context is open and after `close()`.
    ///
    /// **Only on the feed queue** (in a test: on the thread that owns the
    /// decoder). This dereferences the context, which `close()` and the CPU
    /// reopen in `recoverFromHardwareFailure` free on that queue. A host asks
    /// `routeDescription` from its own thread, and that never comes through here.
    var contextSettings: (lowDelay: Bool, activeThreadType: Int32, threadCount: Int32)? {
        guard let context = codecContext else { return nil }
        return Self.settings(of: context)
    }

    private static func settings(
        of context: UnsafeMutablePointer<AVCodecContext>
    ) -> (lowDelay: Bool, activeThreadType: Int32, threadCount: Int32) {
        (context.pointee.flags & AV_CODEC_FLAG_LOW_DELAY != 0,
         context.pointee.active_thread_type, context.pointee.thread_count)
    }

    /// What a live tuning left on the codec context, for the route description.
    /// Empty for a film (no `LiveTuning` was given), which keeps a film's
    /// description exactly as it always was — and takes no lock to say so.
    ///
    /// A string, not a read of the context. `routeDescription` is public through
    /// the pipeline and a host calls it from its own thread, while the feed queue
    /// frees the codec context in `close()` and when VideoToolbox fails and the
    /// decoder reopens on the CPU: dereferencing the context from the host's
    /// thread at that moment is a use after free, at exactly the moment a
    /// fallback is the thing being looked at. So the suffix is made from the open
    /// context once, on the feed queue, right after `avcodec_open2`
    /// (`storeLiveDescription`), and this only copies it out under the lock. It
    /// still says what the decoder is doing and not what it was asked to: it is
    /// read back from the opened context, as before.
    private var liveDescription: String {
        guard live != nil else { return "" }
        return descriptionLock.withLock { storedLiveDescription }
    }

    /// Feed queue only. Makes the live suffix from `context`, or empties it for
    /// `nil` (no context: closed, or about to be freed). A film has no suffix
    /// and no lock is taken for it.
    private func storeLiveDescription(from context: UnsafeMutablePointer<AVCodecContext>?) {
        guard live != nil else { return }
        let suffix = context.map(Self.liveSuffix(of:)) ?? ""
        descriptionLock.withLock { storedLiveDescription = suffix }
    }

    private static func liveSuffix(of context: UnsafeMutablePointer<AVCodecContext>) -> String {
        let settings = Self.settings(of: context)
        var parts: [String] = []
        if settings.lowDelay { parts.append("low delay") }
        if settings.activeThreadType & FF_THREAD_SLICE != 0 {
            parts.append("\(settings.threadCount) slice threads")
        }
        return parts.isEmpty ? "" : " [\(parts.joined(separator: ", "))]"
    }

    /// Whether a live source's video decoder is opened with
    /// `AV_CODEC_FLAG_LOW_DELAY`: only for H.264 and HEVC, and only when the
    /// tuning asks for it. `nil` is a film, which never is.
    ///
    /// Not for every codec because the flag is not the same thing in every
    /// decoder. libavcodec's MPEG-2 decoder takes it as "this stream has no
    /// B-frames" and then hands out pictures in the order they were decoded, so
    /// a stream that does have them — broadcast MPEG-2, the German SD channels
    /// among it — would be shown out of order. That is from libavcodec's
    /// source, not reproduced here (the repository has no MPEG-2 stream); what
    /// the tests show is the picture order of an H.264 stream with B-frames. A
    /// codec this does not name keeps its normal output delay, and the CPU slice
    /// threads, which hold no frame back, are the tuning's whatever the codec.
    static func wantsLowDelay(codecID: AVCodecID, live: LiveTuning?) -> Bool {
        guard let live, live.lowDelayDecode else { return false }
        return codecID == AV_CODEC_ID_H264 || codecID == AV_CODEC_ID_HEVC
    }

    // MARK: - Lifecycle

    /// - Parameters:
    ///   - codecpar: the source stream's parameters. Copied, so the caller may
    ///     close the demuxer's stream while this decoder lives.
    ///   - timeBase: the stream time base; packet and frame timestamps arrive
    ///     in it and `CMTime`s are produced on it.
    ///   - averageFrameRate: `AVStream.avg_frame_rate`, used only for the
    ///     fallback frame duration.
    ///   - sampleAspectRatio: `AVStream.sample_aspect_ratio`, what the container
    ///     says about the shape of a pixel (0:1 when it says nothing). It wins
    ///     over what a frame says, the order `av_guess_sample_aspect_ratio` uses:
    ///     a Matroska file re-stamped to 16:9 holds a stream that still says 1:1.
    ///   - allowHardware: false forces the CPU path (tests, and a host that
    ///     wants deterministic pixel output).
    ///   - deinterlace: run decoded frames through `bwdif` (field-rate, so an
    ///     interlaced 25 fps stream comes out as 50 progressive frames). The
    ///     filter deinterlaces only frames actually flagged interlaced, so
    ///     mixed content passes its progressive stretches through untouched.
    ///   - live: a live source's low-delay flag and CPU slice threads
    ///     (`LiveTuning`); `nil` for a film.
    ///   - onHardwareFallback: called once, with the error code of the call that
    ///     failed, when a hardware decode fails and the decoder reopens on the
    ///     CPU. It runs on the thread that feeds the decoder, **after** the CPU
    ///     context is open and under no lock of the decoder's, and must not
    ///     touch the decoder. `nil`: nobody is told.
    ///   - onHardwareRetry: the same, for the one retry of VideoToolbox that a live
    ///     source's decoder makes when the hardware fails on the first picture
    ///     (called instead of `onHardwareFallback`, never both for one failure).
    ///   - mayRetryHardware: asked before that retry whether the start budget has
    ///     room for it (a retry costs the time to the next keyframe). `nil`: yes.
    ///   - onHardwareRefused: told the pixel format's name when the decoder was opened
    ///     with VideoToolbox and its first picture came in software (`refusalName`),
    ///     before that picture is emitted. `nil`: nobody is told.
    init(
        codecpar: UnsafePointer<AVCodecParameters>,
        timeBase: AVRational,
        averageFrameRate: AVRational = AVRational(num: 0, den: 1),
        sampleAspectRatio: AVRational = AVRational(num: 0, den: 1),
        allowHardware: Bool = true,
        deinterlace: Bool = false,
        live: LiveTuning? = nil,
        onHardwareFallback: (@Sendable (Int32) -> Void)? = nil,
        onHardwareRetry: (@Sendable (Int32) -> Void)? = nil,
        mayRetryHardware: (@Sendable () -> Bool)? = nil,
        onHardwareRefused: (@Sendable (String) -> Void)? = nil
    ) throws {
        self.live = live
        self.onHardwareFallback = onHardwareFallback
        self.onHardwareRetry = onHardwareRetry
        self.mayRetryHardware = mayRetryHardware
        self.onHardwareRefused = onHardwareRefused
        self.codecID = codecpar.pointee.codec_id
        self.codecName = avcodec_get_name(codecID).map { String(cString: $0) } ?? "unknown"
        self.timeBase = timeBase
        self.containerAspectRatio = sampleAspectRatio
        self.wantsDeinterlace = deinterlace
        // Deinterlacing only forfeits hardware decode when the deinterlacer
        // itself is CPU-only. With the VideoToolbox filter available there is
        // nothing to give up.
        self.allowHardware = allowHardware && (!deinterlace || Self.gpuDeinterlaceName != nil)
        if averageFrameRate.num > 0, averageFrameRate.den > 0 {
            self.nominalFrameDuration = CMTime(
                value: CMTimeValue(averageFrameRate.den),
                timescale: CMTimeScale(averageFrameRate.num)
            )
        } else {
            self.nominalFrameDuration = .invalid
        }

        guard let parameters = avcodec_parameters_alloc() else {
            throw Failure.allocationFailed("codec parameters")
        }
        self.codecParameters = parameters
        try FFmpegError.check(
            avcodec_parameters_copy(parameters, codecpar),
            "avcodec_parameters_copy(video decoder)"
        )

        guard let frame = av_frame_alloc() else {
            avcodec_parameters_free(&self.codecParameters)
            throw Failure.allocationFailed("decoder frame")
        }
        self.frame = frame

        try openContext(hardware: allowHardware)
    }

    deinit {
        close()
    }

    func close() {
        // Before the context goes: the description never names a context that is gone.
        storeLiveDescription(from: nil)
        av_frame_free(&frame)
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        if hardwareDeviceContext != nil {
            av_buffer_unref(&hardwareDeviceContext)
        }
        avcodec_parameters_free(&codecParameters)
        teardownFilterGraph()
        transfer = nil
        formatDescription = nil
    }

    private func openContext(hardware: Bool) throws {
        guard let decoder = avcodec_find_decoder(codecID) else {
            throw Failure.decoderUnavailable(codecName)
        }
        guard let context = avcodec_alloc_context3(decoder) else {
            throw Failure.allocationFailed("video decoder context")
        }
        codecContext = context
        try FFmpegError.check(
            avcodec_parameters_to_context(context, codecParameters),
            "avcodec_parameters_to_context(video)"
        )
        context.pointee.pkt_timebase = timeBase

        var wantsHardware = hardware && !hardwareAbandoned
        if wantsHardware {
            do {
                try attachHardwareDevice(decoder: decoder, context: context)
            } catch {
                // No VideoToolbox device (a simulator, a locked-down sandbox):
                // that is a routing detail, not a failure.
                wantsHardware = false
            }
        }
        route = wantsHardware ? .videoToolboxZeroCopy : .softwareCopy
        openedWithHardware = wantsHardware
        // Frame threading is what makes CPU VP9/MPEG-2 keep up with real time
        // on a mobile core; 0 = "as many as the machine has". With the hwaccel
        // attached the CPU does no pixel work, and frame threads only add
        // their count in latency: N threads hold N frames before the first one
        // comes out, felt as a beat of black on every start and seek. One
        // thread there. (The CPU reopen in `recoverFromHardwareFailure` comes
        // back through here with `hardware == false` and gets 0 again.)
        context.pointee.thread_count = wantsHardware ? 1 : 0
        if let live {
            // A live start pays every frame of decoder delay in the black
            // screen of the zap: no reorder delay (H.264 and HEVC only, see
            // `wantsLowDelay`), and on the CPU slice threads, which hold no
            // frame back (frame threads hold one per thread). The hardware
            // route keeps its single thread — the CPU does no pixel work
            // there — and the CPU reopen after a VideoToolbox failure comes
            // back through here with `hardware == false`, so it gets the slice
            // threads too.
            if Self.wantsLowDelay(codecID: codecID, live: live) {
                context.pointee.flags |= AV_CODEC_FLAG_LOW_DELAY
            }
            if live.cpuSliceThreads > 0, !wantsHardware {
                context.pointee.thread_type = FF_THREAD_SLICE
                context.pointee.thread_count = Int32(live.cpuSliceThreads)
            }
        }

        try FFmpegError.check(avcodec_open2(context, decoder, nil), "avcodec_open2(video decoder)")
        // After the open, on this queue: the suffix is read off the context
        // that libavcodec just configured (the active thread type is only
        // known now) and kept as a string for the host's thread.
        storeLiveDescription(from: context)
    }

    /// Find the decoder's VideoToolbox config, create the device, and install
    /// the `get_format` callback that actually opts into it — without the
    /// callback libavcodec picks the software format and the device is ignored.
    private func attachHardwareDevice(
        decoder: UnsafePointer<AVCodec>,
        context: UnsafeMutablePointer<AVCodecContext>
    ) throws {
        var hardwareFormat = AV_PIX_FMT_NONE
        var index: Int32 = 0
        while let config = avcodec_get_hw_config(decoder, index) {
            if config.pointee.device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
               config.pointee.methods & Int32(AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) != 0 {
                hardwareFormat = config.pointee.pix_fmt
                break
            }
            index += 1
        }
        guard hardwareFormat != AV_PIX_FMT_NONE else {
            throw Failure.decoderUnavailable("\(codecName) videotoolbox hwaccel")
        }

        var device: UnsafeMutablePointer<AVBufferRef>?
        try FFmpegError.check(
            av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0),
            "av_hwdevice_ctx_create(videotoolbox)"
        )
        hardwareDeviceContext = device
        context.pointee.hw_device_ctx = av_buffer_ref(device)

        let selection = FormatSelection(hardwareFormat: hardwareFormat)
        formatSelection = selection
        context.pointee.opaque = Unmanaged.passUnretained(selection).toOpaque()
        context.pointee.get_format = { context, formats in
            guard let context, let formats else { return AV_PIX_FMT_NONE }
            guard let opaque = context.pointee.opaque else { return formats[0] }
            let selection = Unmanaged<FormatSelection>.fromOpaque(opaque).takeUnretainedValue()
            var index = 0
            while formats[index] != AV_PIX_FMT_NONE {
                if formats[index] == selection.hardwareFormat {
                    return formats[index]
                }
                index += 1
            }
            // Hardware wasn't offered for this stream after all (a profile the
            // hwaccel declines). The list's head is the decoder's own preferred
            // software format, which the CPU path handles — and `route` corrects
            // itself from the first frame's format, so the diagnostics don't keep
            // claiming a hardware decode that isn't happening.
            return formats[0]
        }
    }

    // MARK: - Decoding

    /// Feed one packet, or `nil` to drain at EOF. Emits every frame the decoder
    /// completed, already stamped and wrapped.
    ///
    /// A hardware decode that fails mid-stream is not propagated: the context is
    /// reopened on the CPU path and the caller is expected to keep feeding (from
    /// the next keyframe, which is where a reopened decoder starts producing).
    func decode(_ packet: UnsafeMutablePointer<AVPacket>?, emit: Emit) throws {
        guard let context = codecContext else { return }
        let sendResult = avcodec_send_packet(context, packet)
        if sendResult < 0, sendResult != swift_AVERROR(EAGAIN), sendResult != swift_AVERROR_EOF() {
            if try recoverFromHardwareFailure(code: sendResult) { return }
            throw FFmpegError(code: sendResult, operation: "avcodec_send_packet(video)")
        }
        try drain(emit: emit)
        if sendResult == swift_AVERROR(EAGAIN) {
            // The decoder was holding output; the drain cleared it, so the
            // packet can be offered again.
            try FFmpegError.check(
                avcodec_send_packet(context, packet),
                "avcodec_send_packet(video, retry)"
            )
            try drain(emit: emit)
        }
    }

    /// EOF, one frame at a time: signal end-of-stream on the first call, then
    /// hand out at most one buffered frame per call so the caller can stop at
    /// its memory cap between them. Returns false once the decoder (and the
    /// deinterlacer's tail) is dry. `decode(nil)` drains everything in one
    /// go, which is the burst this exists to avoid.
    func receiveOneAtEOF(emit: Emit) throws -> Bool {
        guard let context = codecContext, let frame else { return false }
        if !eofSignalled {
            eofSignalled = true
            let sendResult = avcodec_send_packet(context, nil)
            if sendResult < 0, sendResult != swift_AVERROR_EOF() {
                throw FFmpegError(code: sendResult, operation: "avcodec_send_packet(video, EOF)")
            }
        }
        let result = avcodec_receive_frame(context, frame)
        if result == swift_AVERROR_EOF() {
            if wantsDeinterlace { try drainFilter(emit: emit) }
            return false
        }
        if result == swift_AVERROR(EAGAIN) { return true }
        if result < 0 {
            if try recoverFromHardwareFailure(code: result) { return false }
            throw FFmpegError(code: result, operation: "avcodec_receive_frame(video, EOF)")
        }
        noteFirstPicture(frame)
        defer { av_frame_unref(frame) }
        if wantsDeinterlace {
            try filterAndEmit(frame, emit: emit)
        } else {
            try emit(try makeSampleBuffer(from: frame))
        }
        return true
    }

    /// Whether `receiveOneAtEOF` has told the decoder the stream is over.
    /// Cleared by a flush, which is how a seek after EOF starts decoding again.
    private var eofSignalled = false

    /// Drop everything buffered — a seek. Cheap and mandatory: without it the
    /// first frames after a seek are the pre-seek ones. The filter graph goes
    /// with it: `bwdif` holds a frame of context, and pre-seek fields woven
    /// into post-seek frames are exactly the artifact a flush exists to
    /// prevent. It rebuilds lazily from the next frame.
    func flushBuffers() {
        guard let context = codecContext else { return }
        avcodec_flush_buffers(context)
        eofSignalled = false
        // A rejoin asked for by a failure before the flush is moot: the demuxer lands on a
        // keyframe, and what it lands on is fed from the start.
        needsRejoin = false
        teardownFilterGraph()
    }

    /// Memory pressure: return the conversion pool's idle buffers. Only the
    /// CPU route owns a pool; VideoToolbox frames are the decoder's.
    func releaseIdlePixelBuffers() {
        transfer?.releaseIdleBuffers()
    }

    private func drain(emit: Emit) throws {
        guard let context = codecContext, let frame else { return }
        while true {
            let result = avcodec_receive_frame(context, frame)
            if result == swift_AVERROR_EOF() {
                // The decoder is dry for good — let the filter's own tail out.
                if wantsDeinterlace { try drainFilter(emit: emit) }
                return
            }
            if result == swift_AVERROR(EAGAIN) { return }
            if result < 0 {
                if try recoverFromHardwareFailure(code: result) { return }
                throw FFmpegError(code: result, operation: "avcodec_receive_frame(video)")
            }
            noteFirstPicture(frame)
            defer { av_frame_unref(frame) }
            if wantsDeinterlace {
                try filterAndEmit(frame, emit: emit)
            } else {
                let sampleBuffer = try makeSampleBuffer(from: frame)
                try emit(sampleBuffer)
            }
        }
    }

    // MARK: - The first picture

    /// What a live start learns from the first picture the decoder produced, once: that
    /// a picture has come out (`producedPicture`, for every source), and for a live
    /// source whether VideoToolbox was **refused** (the picture came in software
    /// although the decoder was opened with the hardware) and what the picture says
    /// about its fields and its size (`firstPicture`).
    ///
    /// Called on the decoded frame, before it is converted or filtered, so what is read
    /// is what the decoder said and not what a later step made of it. Before the first
    /// picture is emitted, so a refusal is told before the picture it is about. Internal,
    /// not private, for the tests that hand it frames of their own.
    func noteFirstPicture(_ decoded: UnsafeMutablePointer<AVFrame>) {
        producedPicture = true
        guard live != nil, !noticedFirstPicture else { return }
        noticedFirstPicture = true
        firstPicture = Self.pictureFacts(
            flags: decoded.pointee.flags, width: decoded.pointee.width, height: decoded.pointee.height
        )
        if let name = Self.refusalName(
            openedWithHardware: openedWithHardware,
            firstFrameFormat: AVPixelFormat(rawValue: decoded.pointee.format)
        ) {
            onHardwareRefused?(name)
        }
    }

    /// The name of the pixel format a first picture came in when that is a **refusal of
    /// VideoToolbox**, `nil` when it is not: a decoder opened with the hardware whose
    /// first frame is not a VideoToolbox frame. A decoder that never had the hardware
    /// (the CPU was asked for, the device could not be made, or a fallback reopened it
    /// there) did not refuse anything, and a frame that is VideoToolbox's is the route
    /// working. Pure, so the rule is tested without a stream the hardware refuses.
    ///
    /// Why this is not already known: libavcodec's `get_format` hook (see
    /// `attachHardwareDevice`) answers with the software format when the hwaccel
    /// declines a stream - H.264 coded as fields (`frame_mbs_only_flag` 0) is the case
    /// seen - and decoding goes on without an error, so `onHardwareFallback` is never
    /// told. Only the first frame's format shows it.
    static func refusalName(openedWithHardware: Bool, firstFrameFormat: AVPixelFormat) -> String? {
        guard openedWithHardware, firstFrameFormat != AV_PIX_FMT_VIDEOTOOLBOX else { return nil }
        return av_get_pix_fmt_name(firstFrameFormat).map { String(cString: $0) } ?? "unknown"
    }

    /// What the first decoded picture says about its fields and its size (E2): the
    /// interlaced and top-field-first flags the decoder set on the frame, and the
    /// frame's own width and height, which are the **cropped** size (a 1088-line coded
    /// picture with a bottom crop is 1080 here).
    struct FirstPictureFacts: Equatable, Sendable {
        /// `AV_FRAME_FLAG_INTERLACED`: the picture is made of two fields.
        let interlaced: Bool
        /// `AV_FRAME_FLAG_TOP_FIELD_FIRST`, as libavcodec set it. Only means something
        /// for an interlaced picture; it is reported as it is, not hidden for a
        /// progressive one, because a measurement that is tidied up is not one.
        let topFieldFirst: Bool
        let width: Int
        let height: Int

        /// The event the host is told: this and nothing else.
        var event: LiveEvent {
            .firstPictureFields(interlaced: interlaced, topFieldFirst: topFieldFirst, width: width, height: height)
        }
    }

    /// The mapping from what libavcodec put on a frame to what is reported. Pure.
    static func pictureFacts(flags: Int32, width: Int32, height: Int32) -> FirstPictureFacts {
        FirstPictureFacts(
            interlaced: flags & AV_FRAME_FLAG_INTERLACED != 0,
            topFieldFirst: flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0,
            width: Int(width),
            height: Int(height)
        )
    }

    // MARK: - Deinterlacing

    /// `decoded frame → bwdif → 0…2 progressive frames → emit`.
    ///
    /// Internal, not private, so a test can hand it frames it made itself: the
    /// time base and the aspect ratio of what comes out are claims about this
    /// function, and a stream that changes its shape in the middle is not one
    /// the committed fixtures are.
    func filterAndEmit(_ decoded: UnsafeMutablePointer<AVFrame>, emit: Emit) throws {
        if filterGraph == nil {
            try buildFilterGraph(for: decoded)
        }
        guard let filterSource, let filterSink, let filteredFrame else { return }
        try FFmpegError.check(
            av_buffersrc_add_frame(filterSource, decoded),
            "av_buffersrc_add_frame(bwdif)"
        )
        while true {
            let result = av_buffersink_get_frame(filterSink, filteredFrame)
            if result == swift_AVERROR(EAGAIN) || result == swift_AVERROR_EOF() { return }
            try FFmpegError.check(result, "av_buffersink_get_frame(bwdif)")
            defer { av_frame_unref(filteredFrame) }
            let sampleBuffer = try makeSampleBuffer(
                from: filteredFrame, stampedIn: filteredTimeBase(of: filterSink)
            )
            try emit(sampleBuffer)
        }
    }

    /// EOF: `bwdif` holds the last frame until the stream is declared over.
    private func drainFilter(emit: Emit) throws {
        guard let filterSource, let filterSink, let filteredFrame else { return }
        _ = av_buffersrc_add_frame(filterSource, nil)
        while true {
            let result = av_buffersink_get_frame(filterSink, filteredFrame)
            if result == swift_AVERROR(EAGAIN) || result == swift_AVERROR_EOF() { return }
            try FFmpegError.check(result, "av_buffersink_get_frame(bwdif drain)")
            defer { av_frame_unref(filteredFrame) }
            let sampleBuffer = try makeSampleBuffer(
                from: filteredFrame, stampedIn: filteredTimeBase(of: filterSink)
            )
            try emit(sampleBuffer)
        }
    }

    /// The time base the filter graph stamped the frames it put out in — which is
    /// **not** the one it was given them in.
    ///
    /// `bwdif` and `yadif` in field mode put out two frames for every one they
    /// take, and to make room for the second they halve the time base of their
    /// output and double the timestamps to match. Measured on this FFmpeg
    /// (`bwdif`, `mode=send_field`): a 25 fps stream in a time base of 1/1000
    /// comes out as timestamps 0, 40, 80… in a time base of 1/2000, with a
    /// duration of 40 ticks — a field, 20 ms. A timestamp read in the *stream's*
    /// time base is then twice as late as it is, so every deinterlaced frame is
    /// shown at twice its time and the picture runs at half speed against the
    /// sound. The filter does it to a progressive frame it passes through
    /// untouched just the same (`deint=interlaced`), so a stream that is merely
    /// *declared* interlaced, with progressive frames, is hit too.
    ///
    /// The graph says which base it used; this is that answer, with the stream's
    /// own as the fallback for a graph that gives none. `makeSampleBuffer` reads
    /// each frame in it and does not first convert it into the stream's: that
    /// conversion rounds to whole ticks, and in a coarse base (1/25, the MXF and
    /// AVI of an interlaced source) it puts the second field of a frame on the
    /// time of the next frame's first.
    private func filteredTimeBase(of sink: UnsafeMutablePointer<AVFilterContext>) -> AVRational {
        let base = av_buffersink_get_time_base(sink)
        return base.num > 0 && base.den > 0 ? base : timeBase
    }

    /// buffer → deinterlacer → buffersink, dimensioned from a real decoded
    /// frame — the graph needs the true pixel format and SAR, which only a
    /// frame knows (the stream's `codecpar` can lag behind a mid-stream
    /// change).
    ///
    /// Which deinterlacer depends on what the frame *is*. A VideoToolbox frame
    /// carries a `hw_frames_ctx` and gets `yadif_videotoolbox`, which keeps the
    /// pixels on the GPU; a planar frame gets `bwdif`. Both run field-rate with
    /// `deint=interlaced`, so mixed content's progressive stretches pass
    /// through untouched either way.
    private func buildFilterGraph(for decoded: UnsafeMutablePointer<AVFrame>) throws {
        guard let graph = avfilter_graph_alloc() else {
            throw Failure.allocationFailed("filter graph")
        }
        filterGraph = graph

        let sar = decoded.pointee.sample_aspect_ratio
        let args = """
            video_size=\(decoded.pointee.width)x\(decoded.pointee.height):\
            pix_fmt=\(decoded.pointee.format):\
            time_base=\(timeBase.num)/\(timeBase.den):\
            pixel_aspect=\(max(sar.num, 0))/\(max(sar.den, 1))
            """

        var source: UnsafeMutablePointer<AVFilterContext>?
        try FFmpegError.check(
            avfilter_graph_create_filter(
                &source, avfilter_get_by_name("buffer"), "in", args, nil, graph
            ),
            "avfilter_graph_create_filter(buffer)"
        )
        var sink: UnsafeMutablePointer<AVFilterContext>?
        try FFmpegError.check(
            avfilter_graph_create_filter(
                &sink, avfilter_get_by_name("buffersink"), "out", nil, nil, graph
            ),
            "avfilter_graph_create_filter(buffersink)"
        )
        // Field-rate output (an interlaced 25 fps stream becomes 50 progressive
        // frames — motion as broadcast), parity from the frames themselves, and
        // `deint=interlaced` so progressive stretches of mixed content pass
        // through untouched.
        // A hardware frame's format alone doesn't describe it: the filter has
        // to be handed the frame pool it came from, or graph configuration
        // fails with "No hardware frames context provided".
        let isHardwareFrame = decoded.pointee.hw_frames_ctx != nil
        if isHardwareFrame {
            guard let params = av_buffersrc_parameters_alloc() else {
                throw Failure.allocationFailed("buffersrc parameters")
            }
            defer {
                var freeable: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(params)
                av_freep(&freeable)
            }
            params.pointee.format = decoded.pointee.format
            params.pointee.width = decoded.pointee.width
            params.pointee.height = decoded.pointee.height
            params.pointee.time_base = timeBase
            params.pointee.sample_aspect_ratio = sar
            // Borrowed, not owned: `av_buffersrc_parameters_set` refs it.
            params.pointee.hw_frames_ctx = decoded.pointee.hw_frames_ctx
            try FFmpegError.check(
                av_buffersrc_parameters_set(source, params),
                "av_buffersrc_parameters_set"
            )
        }

        let deinterlacerName = isHardwareFrame
            ? (Self.gpuDeinterlaceName ?? "bwdif")
            : "bwdif"
        var deint: UnsafeMutablePointer<AVFilterContext>?
        try FFmpegError.check(
            avfilter_graph_create_filter(
                &deint, avfilter_get_by_name(deinterlacerName), "deint",
                "mode=send_field:parity=auto:deint=interlaced", nil, graph
            ),
            "avfilter_graph_create_filter(\(deinterlacerName))"
        )
        try FFmpegError.check(
            avfilter_link(source, 0, deint, 0), "avfilter_link(in→\(deinterlacerName))"
        )
        try FFmpegError.check(
            avfilter_link(deint, 0, sink, 0), "avfilter_link(\(deinterlacerName)→out)"
        )
        try FFmpegError.check(avfilter_graph_config(graph, nil), "avfilter_graph_config")

        guard let filtered = av_frame_alloc() else {
            throw Failure.allocationFailed("filtered frame")
        }
        filterSource = source
        filterSink = sink
        filteredFrame = filtered
    }

    private func teardownFilterGraph() {
        if filterGraph != nil {
            avfilter_graph_free(&filterGraph)
        }
        filterSource = nil
        filterSink = nil
        av_frame_free(&filteredFrame)
    }

    /// If we were on the hardware route, abandon it and reopen in software.
    /// Returns true when the caller should treat the failing call as handled.
    ///
    /// **A live source gets one more try first**, when the hardware fails on its
    /// very first picture (`producedPicture`) and the host's start budget has room
    /// for it (`mayRetryHardware`): the failure of a first picture is more often the
    /// decoder's set-up on a keyframe it was started blind on than a verdict on the
    /// stream, and the rejoin that follows (`needsRejoin`) starts it again at a
    /// keyframe that carries what it needs. Once per decoder; the second failure,
    /// one that comes too late for the budget, and one in the middle of a stream
    /// that was playing are the fallback below, as before.
    ///
    /// In both cases the failing packet is gone and the new context has never seen
    /// the stream's parameter sets, so a live source's owner is told to join again
    /// (`needsRejoin`). A film's reopened decoder is simply fed on, as it always was.
    ///
    /// - Parameter code: the error the failing libavcodec call returned. It is
    ///   what the owner is told (`onHardwareFallback`, or `onHardwareRetry`) when the
    ///   fallback or the retry happens, so that the cost of VideoToolbox giving up
    ///   reaches a log with its reason; every call site passes the one it is looking
    ///   at. A call that finds the decoder already on the CPU (or never on the
    ///   hardware) is not a fallback and reports nothing. Internal, not private, for
    ///   the test that calls the seam with a code of its own.
    func recoverFromHardwareFailure(code: Int32) throws -> Bool {
        guard route == .videoToolboxZeroCopy, !hardwareAbandoned else { return false }
        if live != nil, !producedPicture, hardwareRetries == 0, mayRetryHardware?() ?? true {
            hardwareRetries += 1
            try reopenContext(hardware: true)
            needsRejoin = true
            if route == .videoToolboxZeroCopy {
                onHardwareRetry?(code)
                return true
            }
            // The device could not be made this time: the context that opened is a CPU
            // one, so what happened is the fallback after all, and is said as one.
            hardwareAbandoned = true
            onHardwareFallback?(code)
            return true
        }
        hardwareAbandoned = true
        try reopenContext(hardware: false)
        if live != nil { needsRejoin = true }
        // Said once the CPU context is open - a fallback that failed to open
        // throws instead, and nothing fell back to anything - and from here, on
        // the queue that feeds the decoder, outside every lock of this class:
        // the owner may read what the decoder says about its route.
        onHardwareFallback?(code)
        return true
    }

    /// **Live only** (a film's decoder is never routed, and answers `false`): the stream's
    /// own SPS says its pictures are coded as fields or with macroblock-adaptive frame/field
    /// coding (`frame_mbs_only_flag` 0), which Apple's hardware decoder refuses - it answers
    /// the first frame with an error, and libavcodec then falls back to software on its own,
    /// without a word, after a start has been paid for on a decoder that cannot decode the
    /// stream. This takes the hardware away **before the first decode**: the context is
    /// reopened for the CPU (with the live slice threads, as every CPU reopen is), the
    /// deinterlacer is turned on (the pictures are fields, whatever the container said about
    /// them), and the hardware is not tried again for this stream.
    ///
    /// Nothing has been fed yet, so nothing is lost and no rejoin is asked for: the keyframe
    /// the owner is about to hand over is the first this decoder sees.
    ///
    /// - Returns: whether the hardware was taken away - `false` for a decoder that was never on
    ///   it (the CPU was asked for, or the machine has no VideoToolbox device), which only gets
    ///   the deinterlacer.
    @discardableResult
    func routeForInterlacedCoding() throws -> Bool {
        guard live != nil else { return false }
        wantsDeinterlace = true
        guard openedWithHardware, !hardwareAbandoned else { return false }
        hardwareAbandoned = true
        try reopenContext(hardware: false)
        return true
    }

    /// The decoder says it was reopened (`needsRejoin`) without a hardware failure to cause it:
    /// what `recoverFromHardwareFailure` leaves behind, for a test of the owner's side on the
    /// CPU route. Live only, as the real flag is. For tests.
    func requestRejoinForTesting() {
        if live != nil { needsRejoin = true }
    }

    /// Whether the owner has to start the join again, once: the flag is cleared by
    /// the asking. The pipeline asks after every packet it hands the decoder.
    func consumeRejoin() -> Bool {
        let pending = needsRejoin
        needsRejoin = false
        return pending
    }

    /// Close the codec context (and the hardware device it holds) and open a new
    /// one, for the hardware or for the CPU, on the parameters kept. The pixel shape
    /// changes with the route, so neither the transfer nor the format description
    /// survives.
    private func reopenContext(hardware: Bool) throws {
        // The hardware context's description goes with it; the new one is made
        // after the reopen below (and stays empty if that open fails).
        storeLiveDescription(from: nil)
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        if hardwareDeviceContext != nil {
            av_buffer_unref(&hardwareDeviceContext)
        }
        formatSelection = nil
        transfer = nil
        formatDescription = nil
        try openContext(hardware: hardware)
    }

    // MARK: - Frame → CMSampleBuffer

    /// - Parameter frameTimeBase: the time base the frame's `pts` and `duration`
    ///   are in. `nil` is the stream's own, which is what a frame straight from
    ///   the decoder has; a frame out of the deinterlacer has its graph's
    ///   (`filteredTimeBase`). Internal, not private, for the tests that make a
    ///   frame by hand.
    func makeSampleBuffer(
        from frame: UnsafeMutablePointer<AVFrame>, stampedIn frameTimeBase: AVRational? = nil
    ) throws -> CMSampleBuffer {
        let pixelBuffer = try pixelBuffer(for: frame)
        // Before the format description is looked at: the description takes the
        // aspect ratio from the buffer, and is rebuilt when it stops matching.
        attachPixelAspectRatio(to: pixelBuffer, of: frame)

        if formatDescription == nil
            || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: pixelBuffer) {
            var description: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &description
            )
            guard status == noErr, let description else {
                throw Failure.formatDescriptionFailed(status)
            }
            formatDescription = description
        }

        let frameBase = frameTimeBase ?? timeBase
        let hasPTS = frame.pointee.pts != swift_AV_NOPTS_VALUE()
        let rawPTS = hasPTS ? frame.pointee.pts : frame.pointee.best_effort_timestamp
        let presentationTime: CMTime = rawPTS != swift_AV_NOPTS_VALUE()
            // The frame's own timestamp is in the frame's time base; the
            // decoder's guess (`best_effort_timestamp`) is in the stream's,
            // which a filter does not touch.
            ? Self.time(ofTicks: rawPTS, in: hasPTS ? frameBase : timeBase)
            : .invalid
        let duration: CMTime = frame.pointee.duration > 0
            ? Self.time(ofTicks: frame.pointee.duration, in: frameBase)
            : nominalFrameDuration

        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTime,
            // Decode order is libavcodec's business; the layer only ever needs
            // presentation order, which is what receive_frame already gives us.
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription!,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw Failure.sampleBufferCreationFailed(status)
        }
        return sampleBuffer
    }

    // MARK: - Pixel aspect ratio

    /// Says how wide a pixel is, to whoever shows the picture. A decoded picture
    /// is an array of pixels and nothing more; PAL's 720×576 is 4:3 or 16:9 only
    /// because the stream says its pixels are 16:15 or 64:45 as wide as they are
    /// tall, and a picture that does not carry that is shown at 5:4, whatever
    /// the programme is — a 16:9 one squeezed in from the sides.
    ///
    /// Only a picture whose pixels are *not* square carries it. A square-pixel
    /// source (nearly every film) gets nothing attached, which is what it was
    /// shown with before this existed, and so does one whose shape nothing says.
    /// A change inside the stream (a channel that switches between 4:3 and 16:9)
    /// is followed picture by picture: the format description is made from the
    /// buffer and `makeSampleBuffer` rebuilds it when it stops matching.
    ///
    /// The VideoToolbox route needs the same, and not only because the buffer is
    /// not ours: VideoToolbox stamps its pictures with what the bitstream says,
    /// which is 1:1 for a stream that leaves the shape to its container, so an
    /// anamorphic Matroska must overwrite it. A square picture on that route is
    /// left as VideoToolbox made it.
    private func attachPixelAspectRatio(
        to pixelBuffer: CVPixelBuffer, of frame: UnsafeMutablePointer<AVFrame>
    ) {
        guard let aspect = Self.nonSquarePixelAspect(
            container: containerAspectRatio, frame: frame.pointee.sample_aspect_ratio
        ) else { return }
        let spacing: [String: Int] = [
            kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String: aspect.horizontal,
            kCVImageBufferPixelAspectRatioVerticalSpacingKey as String: aspect.vertical,
        ]
        CVBufferSetAttachment(
            pixelBuffer, kCVImageBufferPixelAspectRatioKey, spacing as CFDictionary, .shouldPropagate
        )
    }

    /// The aspect ratio of a pixel (width : height, reduced) when it is not
    /// square, or `nil` when it is square or nothing says.
    ///
    /// The container's word comes first and the frame's is the fallback, the order
    /// `av_guess_sample_aspect_ratio` and `SourceProbe` use. Both sides are
    /// needed: a Matroska or MP4 carries the shape in the container and its
    /// H.264 usually says 1:1 or nothing, while a transport stream carries none
    /// in the container and says it in every picture's sequence header — where it
    /// changes with the programme. A container that says 1:1 has spoken: the frame
    /// is not asked then. Unknown is a numerator or denominator that is not
    /// positive (libavutil's 0:1).
    static func nonSquarePixelAspect(
        container: AVRational, frame: AVRational
    ) -> (horizontal: Int, vertical: Int)? {
        for candidate in [container, frame] where candidate.num > 0 && candidate.den > 0 {
            var numerator = Int(candidate.num)
            var denominator = Int(candidate.den)
            var (a, b) = (numerator, denominator)
            while b != 0 { (a, b) = (b, a % b) }
            numerator /= a
            denominator /= a
            return numerator == denominator ? nil : (numerator, denominator)
        }
        return nil
    }

    /// `ticks` of `base` as a `CMTime`: the time base straight into the `CMTime`
    /// (value = ticks × num, timescale = den), so the source's exact rational
    /// survives instead of going through a Double.
    private static func time(ofTicks ticks: Int64, in base: AVRational) -> CMTime {
        CMTime(value: CMTimeValue(ticks * Int64(base.num)), timescale: CMTimeScale(base.den))
    }

    /// The zero-copy fork: a VideoToolbox frame already *is* a `CVPixelBuffer`.
    private func pixelBuffer(for frame: UnsafeMutablePointer<AVFrame>) throws -> CVPixelBuffer {
        if AVPixelFormat(rawValue: frame.pointee.format) == AV_PIX_FMT_VIDEOTOOLBOX,
           let raw = frame.pointee.data.3 {
            route = .videoToolboxZeroCopy
            // `data[3]` holds the CVPixelBufferRef itself (not a pointer to it).
            // Unretained: the `CMSampleBuffer` we hand it to takes its own
            // reference, and the frame keeps this one until `av_frame_unref`.
            return Unmanaged<CVPixelBuffer>
                .fromOpaque(UnsafeRawPointer(raw))
                .takeUnretainedValue()
        }

        route = .softwareCopy
        let format = AVPixelFormat(rawValue: frame.pointee.format)
        if transfer?.matches(width: frame.pointee.width, height: frame.pointee.height, format: format) != true {
            transfer = try PixelBufferTransfer(
                width: frame.pointee.width,
                height: frame.pointee.height,
                sourceFormat: format,
                fullRange: frame.pointee.color_range == AVCOL_RANGE_JPEG
            )
            formatDescription = nil
        }
        guard let transfer else { throw Failure.allocationFailed("pixel transfer") }
        return try transfer.transfer(frame)
    }
}
