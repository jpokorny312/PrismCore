import Testing
import Foundation
import AVFoundation
import CoreMedia
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// What a **live** source — a channel entered wherever it happens to be, over a
/// connection that has no index and cannot go back — needs from the engine that
/// a film does not (`LiveTuning`): analysis caps, an input that is adopted where
/// the probe left it, the host's audio pick, and a join that does not feed the
/// decoders what they cannot start from.
///
/// Every claim about a *live* source here has its film counterpart in the same
/// test: "is not rewound", "does not reach the decoder" and "is an error" mean
/// something only next to the case where the opposite happens.
///
/// The transport streams are made out of the committed `h264_ac3_30s.ts` at
/// test time (`TransportStreamFixture`): cut in the middle of a group of
/// pictures, with one picture or one audio frame damaged. The live input is the
/// shape the app really has — a loopback relay that answers one plain 200 with
/// no `Accept-Ranges`, so the input FFmpeg opens reports `pb.seekable == 0` —
/// and not a `PrismCoreInput`, which cannot be one: it is refused at open when
/// it has no length, and trusted to seek when it has.
@Suite("Live input", .serialized)
struct LiveInputTests {

    // MARK: - Helpers

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    /// The results of every `avformat_seek_file` the pipeline asked for.
    private final class SeekLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Int32] = []
        func record(_ result: Int32) { lock.withLock { stored.append(result) } }
        var results: [Int32] { lock.withLock { stored } }
    }

    private struct Rig {
        let pipeline: SoftwarePlaybackPipeline
        let video: RecordingVideoSink
        let audio: RecordingAudioSink
        let timeline: RecordingTimeline
        let seeks: SeekLog

        /// The presentation time of the first picture the renderer was given.
        var firstPictureSeconds: Double? {
            video.enqueued.first.map { CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)) }
        }
    }

    /// A pipeline on recording renderers whose rewinds are counted. The seek is
    /// the real one — only its outcome is written down.
    private func makeRig(live: LiveTuning?, timing: SoftwarePlaybackPipeline.Timing = .real) -> Rig {
        let video = RecordingVideoSink()
        let audio = RecordingAudioSink()
        let timeline = RecordingTimeline()
        let seeks = SeekLog()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: audio, timeline: timeline,
            allowHardwareDecode: false, live: live, timing: timing,
            demuxSeek: { input, target in
                let result = avformat_seek_file(input, -1, Int64.min, target, target, AVSEEK_FLAG_BACKWARD)
                seeks.record(result)
                return result
            }
        )
        return Rig(pipeline: pipeline, video: video, audio: audio, timeline: timeline, seeks: seeks)
    }

    /// The error `load` ends with, if it does.
    private func loadError(_ load: () throws -> Void) -> FFmpegError? {
        do { try load() } catch { return error as? FFmpegError }
        return nil
    }

    /// Play to the end of the source, or to the failure: the renderers are the
    /// test's, so "playing" is `playOut()` until the feed loop has read all
    /// there is (it then asks the clock for the end) or has given up. The feed
    /// queue is waited for before every pull, so that what the loop reads (the
    /// state, the timeline's pending boundary) has settled; the pull itself is
    /// the stand-in renderers' `playOut()`, which runs the pipeline's pull block
    /// on the queue the pipeline gave them, as a real renderer's callback does —
    /// it never overlaps the feed queue's own work.
    private func playToTheEnd(_ rig: Rig, limit: Int = 800) {
        rig.pipeline.play()
        rig.pipeline.waitForFeedQueue()
        for _ in 0..<limit {
            if rig.pipeline.state == .failed || rig.timeline.pendingBoundary != nil { return }
            rig.video.playOut()
            rig.audio.playOut()
            rig.pipeline.waitForFeedQueue()
        }
    }

    /// A loopback relay for one transport stream: every request gets the whole
    /// stream as a plain 200, no `Accept-Ranges`, no range support — what the
    /// app's own relay in front of a tuner does.
    private func relay(of stream: TransportStreamFixture) async throws -> (origin: ScriptedHTTPServer, url: URL) {
        let body = stream.data
        let origin = try ScriptedHTTPServer { _ in
            .respond(status: 200, headers: ["Content-Type": "video/mp2t"], body: body)
        }
        let root = try await origin.start()
        return (origin, root.appendingPathComponent("live.ts"))
    }

    /// The entries of an options dictionary, in the order they were set.
    private func entries(of dictionary: OpaquePointer?) -> [String] {
        var result: [String] = []
        var previous: UnsafePointer<AVDictionaryEntry>?
        while let entry = av_dict_get(dictionary, "", previous, AV_DICT_IGNORE_SUFFIX) {
            result.append("\(String(cString: entry.pointee.key))=\(String(cString: entry.pointee.value))")
            previous = UnsafePointer(entry)
        }
        return result
    }

    /// The first picture of a stream joined `pictures` pictures before a keyframe.
    private struct Join {
        let stream: TransportStreamFixture
        /// Pictures in front of the keyframe: the ones a join cannot decode.
        let leadingPictures: Int
        /// When the keyframe is shown, in seconds on the stream's own axis.
        let keyframeSeconds: Double
    }

    private func makeJoin(picturesBeforeKeyframe pictures: Int = 6) throws -> Join {
        let cut = try TransportStreamFixture.load().joined(picturesBeforeKeyframe: pictures)
        let keyframePacket = cut.videoStarts[cut.keyframeIndex].packet
        return Join(
            stream: cut.stream, leadingPictures: pictures,
            keyframeSeconds: try cut.stream.presentationSeconds(ofPESStartingIn: keyframePacket)
        )
    }

    /// A video decoder on the h264 fixture's stream, made the way the pipeline makes one. (The decoder copies the
    /// codec parameters it is given, so the probe they were read from need not outlive the call.)
    private func videoDecoder(live: LiveTuning?, hardware: Bool = false) throws -> SoftwareVideoDecoder {
        let probed = try SourceProbe.open(url: fixture("h264_aac.mkv"))
        return try withExtendedLifetime(probed) {
            let context = try #require(probed.peekContextForTesting())
            let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
            let stream = try #require(context.pointee.streams[Int(index)])
            return try SoftwareVideoDecoder(
                codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base,
                averageFrameRate: stream.pointee.avg_frame_rate, allowHardware: hardware, live: live
            )
        }
    }

    /// A CPU video decoder on parameters that do no more than name a codec and a size: what `avcodec_open2` needs of
    /// a decoder that finds its headers in the stream, which is each codec this is used with. It is how a codec the
    /// repository has no stream of (MPEG-2) gets a real, open codec context.
    private func videoDecoder(codec: AVCodecID, live: LiveTuning?) throws -> SoftwareVideoDecoder {
        var parameters = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&parameters) }
        let named = try #require(parameters)
        named.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        named.pointee.codec_id = codec
        named.pointee.width = 320
        named.pointee.height = 240
        return try SoftwareVideoDecoder(
            codecpar: named, timeBase: AVRational(num: 1, den: 90_000), allowHardware: false, live: live
        )
    }

    private func codecName(_ id: AVCodecID) -> String {
        avcodec_get_name(id).map { String(cString: $0) } ?? "unknown"
    }

    /// The text between the braces of the computed property `var <name>: String { … }` in Swift source, `//`
    /// comments left out: found by counting braces, which is all it knows of Swift (the two bodies it is pointed at
    /// have no brace inside a string literal). `nil` when the source has no such property.
    private func bodyOfComputedProperty(_ name: String, in source: String) -> String? {
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            .joined(separator: "\n")
        guard let declaration = code.range(of: "var \(name): String {") else { return nil }
        var depth = 1
        var index = declaration.upperBound
        while index < code.endIndex {
            if code[index] == "{" { depth += 1 }
            if code[index] == "}" { depth -= 1 }
            if depth == 0 { return String(code[declaration.upperBound..<index]) }
            index = code.index(after: index)
        }
        return nil
    }

    /// What in a property body reaches the codec context: the context itself, the `contextSettings` seam that
    /// dereferences it, or a `pointee` of anything.
    private func codecContextReads(in body: String) -> [String] {
        ["codecContext", "contextSettings", ".pointee"].filter { body.contains($0) }
    }

    // MARK: - The options

    @Test("The three analysis caps come from the live tuning and only from it")
    func theOptionsOfAnOpenCarryTheLiveCapsOnlyForALiveSource() {
        // What the tuning is: the probe's measured combination, no more fields than it needs.
        let measured = LiveTuning.measured
        #expect(measured == LiveTuning())
        #expect(measured.analyzeDurationMicroseconds == 500_000)
        #expect(measured.probeSizeBytes == 524_288)
        #expect(measured.fpsProbeSize == 3)
        #expect(measured.lowDelayDecode)
        #expect(measured.cpuSliceThreads == 2)
        #expect(measured.skipUndecodableBeforeFirstKeyframe)

        // A film: the dictionary this function always made, entry by entry and in order.
        var film = SourceOpenTuning.makeOptions(httpHeaders: [:])
        defer { av_dict_free(&film) }
        #expect(entries(of: film) == [
            "protocol_whitelist=file,http,tcp", "max_redirects=0",
            "reconnect=1", "reconnect_streamed=1",
            "probesize=4194304", "analyzeduration=2000000",
        ])
        var filmWithHeaders = SourceOpenTuning.makeOptions(httpHeaders: ["X-Test": "1"])
        defer { av_dict_free(&filmWithHeaders) }
        #expect(entries(of: filmWithHeaders) == [
            "protocol_whitelist=file,http,tcp", "max_redirects=0", "headers=X-Test: 1\r\n",
            "reconnect=1", "reconnect_streamed=1",
            "probesize=4194304", "analyzeduration=2000000",
        ])

        // A live source: the same dictionary but for the three caps, which are the tuning's — and
        // `fpsprobesize`, which only a live open sets.
        var live = SourceOpenTuning.makeOptions(httpHeaders: [:], live: LiveTuning())
        defer { av_dict_free(&live) }
        #expect(entries(of: live) == [
            "protocol_whitelist=file,http,tcp", "max_redirects=0",
            "reconnect=1", "reconnect_streamed=1",
            "probesize=524288", "analyzeduration=500000",
            "fpsprobesize=3",
        ])

        // They are the tuning's values, not constants that happen to agree.
        var custom = SourceOpenTuning.makeOptions(
            httpHeaders: [:],
            live: LiveTuning(analyzeDurationMicroseconds: 123_000, probeSizeBytes: 65_536, fpsProbeSize: 7)
        )
        defer { av_dict_free(&custom) }
        #expect(entries(of: custom).suffix(3) == ["probesize=65536", "analyzeduration=123000", "fpsprobesize=7"])
    }

    @Test("The caps the options ask for are the caps the format context holds, probe and pipeline")
    func theCapsReachTheFormatContextOfTheProbeAndOfThePipelinesOwnOpen() async throws {
        let url = try fixture("h264_multi_audio.mkv")
        let custom = LiveTuning(analyzeDurationMicroseconds: 123_000, probeSizeBytes: 65_536, fpsProbeSize: 7)

        // The probe's open (`SourceProbe.openDetached(live:)`): a film's caps, the measured live ones, and a
        // tuning's own — each from its own value, and a film's `fpsprobesize` is libavformat's unset -1.
        let filmProbed = try await SourceProbe.openDetached(url: url)
        let filmContext = try #require(filmProbed.peekContextForTesting())
        #expect(filmContext.pointee.probesize == 4_194_304)
        #expect(filmContext.pointee.max_analyze_duration == 2_000_000)
        #expect(filmContext.pointee.fps_probe_size == -1)
        let liveProbed = try await SourceProbe.openDetached(url: url, live: LiveTuning())
        let liveContext = try #require(liveProbed.peekContextForTesting())
        #expect(liveContext.pointee.probesize == 524_288)
        #expect(liveContext.pointee.max_analyze_duration == 500_000)
        #expect(liveContext.pointee.fps_probe_size == 3)
        let customProbed = try await SourceProbe.openDetached(url: url, live: custom)
        let customContext = try #require(customProbed.peekContextForTesting())
        #expect(customContext.pointee.probesize == 65_536)
        #expect(customContext.pointee.max_analyze_duration == 123_000)
        #expect(customContext.pointee.fps_probe_size == 7)

        // The pipeline's own open (`load(url:)`, no probe to adopt): the same, from the pipeline's tuning.
        let film = makeRig(live: nil)
        #expect(film.pipeline.openCaps == nil, "there is no context before a load")
        try film.pipeline.load(url: url)
        defer { film.pipeline.stop() }
        let filmCaps = try #require(film.pipeline.openCaps)
        #expect(filmCaps.probeSizeBytes == 4_194_304)
        #expect(filmCaps.analyzeDurationMicroseconds == 2_000_000)
        #expect(filmCaps.fpsProbeSize == -1)
        let live = makeRig(live: LiveTuning())
        try live.pipeline.load(url: url)
        defer { live.pipeline.stop() }
        let liveCaps = try #require(live.pipeline.openCaps)
        #expect(liveCaps.probeSizeBytes == 524_288)
        #expect(liveCaps.analyzeDurationMicroseconds == 500_000)
        #expect(liveCaps.fpsProbeSize == 3)
        let tuned = makeRig(live: custom)
        try tuned.pipeline.load(url: url)
        defer { tuned.pipeline.stop() }
        let tunedCaps = try #require(tuned.pipeline.openCaps)
        #expect(tunedCaps.probeSizeBytes == 65_536)
        #expect(tunedCaps.analyzeDurationMicroseconds == 123_000)
        #expect(tunedCaps.fpsProbeSize == 7)
    }

    // MARK: - The input

    /// Read packets off a probed input until it has been read `bytes` deep —
    /// what the probe's interlace verification does to an input it hands over
    /// (it decodes a dozen pictures out of it), and what takes the head of an
    /// input that cannot seek out of reach. Out of reach only once FFmpeg's read
    /// buffer has moved on: it keeps the head of a stream, up to the probe size
    /// (4 MB for a film), and a rewind inside that window *works* — which says
    /// nothing about an input that cannot seek, and is why the stream below is
    /// longer than that.
    private func readDeep(_ probed: ProbedSource, bytes: Int64) throws {
        let context = try #require(probed.peekContextForTesting())
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        while avio_tell(context.pointee.pb) < bytes, av_read_frame(context, packet) >= 0 {
            av_packet_unref(packet)
        }
        try #require(avio_tell(context.pointee.pb) >= bytes, "the stream is shorter than the read the test needs")
    }

    @Test("A live input that cannot seek is neither rewound nor opened a second time")
    func testALiveInputThatCannotSeekIsNeitherRewoundNorOpenedTwice() async throws {
        let join = try makeJoin()
        // A channel that has been on for a while: 8 times the stream, 6 MB, behind a relay.
        let (origin, url) = try await relay(of: try join.stream.repeated(8))
        defer { origin.stop() }
        // How deep into it the probe's reads have taken the input by the time the pipeline gets it:
        // past the 4 MB that a film's probe keeps within reach of a rewind.
        let depth: Int64 = 5_000_000

        // --- A live channel through the relay ---
        let probed = try await SourceProbe.openDetached(url: url, live: LiveTuning())
        let context = try #require(probed.peekContextForTesting())
        // The precondition, proven: this input cannot seek, and the probe has been the origin's only request.
        try #require(context.pointee.pb.pointee.seekable == 0, "the relay's input must not be seekable")
        try #require(origin.requests.count == 1)
        try readDeep(probed, bytes: depth)

        let channel = makeRig(live: LiveTuning())
        try channel.pipeline.load(probed: probed)
        defer { channel.pipeline.stop() }
        channel.pipeline.waitForFeedQueue()

        #expect(channel.seeks.results.isEmpty, "a live input that cannot seek was rewound")
        #expect(origin.requests.count == 1, "a live input was opened a second time")
        #expect(channel.pipeline.state == .paused)
        // It plays on from where the probe left it: the first picture is a keyframe far into the
        // stream, not the first one of its head.
        let channelFirstPicture = try #require(channel.firstPictureSeconds)
        #expect(channelFirstPicture > join.keyframeSeconds + 1)

        // --- The counter-proof: the same relay, read as deep, and no live tuning ---
        let filmProbed = try await SourceProbe.openDetached(url: url)
        let filmContext = try #require(filmProbed.peekContextForTesting())
        try #require(filmContext.pointee.pb.pointee.seekable == 0, "the relay's input must not be seekable")
        try readDeep(filmProbed, bytes: depth)
        let requestsBeforeFilm = origin.requests.count

        let film = makeRig(live: nil)
        try film.pipeline.load(probed: filmProbed)
        defer { film.pipeline.stop() }
        film.pipeline.waitForFeedQueue()

        // The rewind was tried. This input cannot go back by itself (`seekable == 0`, above), so FFmpeg goes
        // back the only way it can — it asks the origin for the stream again, from its start: one more
        // request, which for a channel is a second subscription to the tuner. (Where the rewind fails
        // instead, the pipeline opens the source afresh and the origin sees the same extra request.)
        try #require(film.seeks.results.count == 1, "a film was not rewound")
        #expect(origin.requests.count == requestsBeforeFilm + 1, "a rewind of an input that cannot seek costs the origin a request")
        // From the start: the picture a film begins with is the first keyframe of the stream.
        let filmFirstPicture = try #require(film.firstPictureSeconds)
        #expect(abs(filmFirstPicture - join.keyframeSeconds) < 0.001)

        // --- And a live pipeline on an input that CAN seek rewinds like any film ---
        let file = try join.stream.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let fileProbed = try await SourceProbe.openDetached(url: file, live: LiveTuning())
        let fileContext = try #require(fileProbed.peekContextForTesting())
        try #require(fileContext.pointee.pb.pointee.seekable != 0)
        try readDeep(fileProbed, bytes: 300_000)
        let seekable = makeRig(live: LiveTuning())
        try seekable.pipeline.load(probed: fileProbed)
        defer { seekable.pipeline.stop() }
        seekable.pipeline.waitForFeedQueue()
        #expect(seekable.seeks.results.count == 1, "live must not stop an input that can seek from being rewound")
        #expect(seekable.seeks.results.first.map { $0 >= 0 } == true)
        let seekableFirstPicture = try #require(seekable.firstPictureSeconds)
        #expect(abs(seekableFirstPicture - join.keyframeSeconds) < 0.001, "the rewound input starts at its head")
    }

    // MARK: - The audio pick

    @Test("The host's audio pick wins over the best stream")
    func testTheHostsAudioPickWinsOverTheBestStream() throws {
        let url = try fixture("h264_multi_audio.mkv")

        func channelCount(of buffer: CMSampleBuffer) -> Int? {
            CMSampleBufferGetFormatDescription(buffer)
                .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0) }
                .map { Int($0.pointee.mChannelsPerFrame) }
        }
        func play(pick: Int?) throws -> (selected: Int?, channels: Set<Int>) {
            let probed = try SourceProbe.open(url: url)
            let rig = makeRig(live: nil)
            try rig.pipeline.load(probed: probed, audioStreamIndex: pick)
            defer { rig.pipeline.stop() }
            rig.pipeline.waitForFeedQueue()
            return (rig.pipeline.selectedAudioStreamIndex, Set(rig.audio.enqueued.compactMap(channelCount(of:))))
        }

        // The precondition: two audio streams, and libavformat's best one is not the second.
        let probed = try SourceProbe.open(url: url)
        try withExtendedLifetime(probed) {
            let context = try #require(probed.peekContextForTesting())
            #expect(probed.info.audioTracks.map(\.streamIndex) == [1, 2])
            try #require(av_find_best_stream(context, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0) == 1)
        }

        // Without a pick the best stream plays (AAC stereo)…
        let best = try play(pick: nil)
        #expect(best.selected == 1)
        #expect(best.channels == [2])
        // …with the host's pick, the one it chose (AC-3 5.1) — whatever the analysis found best.
        let picked = try play(pick: 2)
        #expect(picked.selected == 2)
        #expect(picked.channels == [6])
        // The pick can be the best stream itself, too.
        #expect(try play(pick: 1).selected == 1)

        // A pick that is not an audio stream of this source is ignored, as if none had been made.
        for notAudio in [0, 99, -1] {
            let ignored = try play(pick: notAudio)
            #expect(ignored.selected == 1, "pick \(notAudio) should fall back to the best stream")
            #expect(ignored.channels == [2])
        }
    }

    // MARK: - The join

    @Test("Packets before the first keyframe go to the decoder only for a film")
    func testPacketsBeforeTheFirstKeyframeAreSkippedOnlyForALiveSource() throws {
        let join = try makeJoin()
        // A channel is entered mid-GOP: six pictures that refer to ones nobody has, and one of them
        // is one the decoder cannot make anything of (its slice header is invalid).
        var damaged = join.stream
        try damaged.breakVideoSlice(inPES: 2)
        let damagedFile = try damaged.write()
        let cleanFile = try join.stream.write()
        defer { for file in [damagedFile, cleanFile] { try? FileManager.default.removeItem(at: file) } }

        // --- Live: none of the six goes to the decoder; the stream starts at its keyframe ---
        let live = makeRig(live: LiveTuning())
        try live.pipeline.load(url: damagedFile)
        defer { live.pipeline.stop() }
        live.pipeline.waitForFeedQueue()
        #expect(live.pipeline.state == .paused)
        #expect(live.pipeline.skippedPackets.video == join.leadingPictures)
        let liveFirstPicture = try #require(live.firstPictureSeconds)
        #expect(abs(liveFirstPicture - join.keyframeSeconds) < 0.001)

        // --- A film: the same bytes, and the decoder is fed what it was always fed ---
        let film = makeRig(live: nil)
        let rejected = loadError { try film.pipeline.load(url: damagedFile) }
        defer { film.pipeline.stop() }
        // The picture the decoder cannot read is read: that is what "goes to the decoder" is…
        #expect(rejected?.code == swift_AVERROR_INVALIDDATA(), "\(String(describing: rejected))")
        #expect(film.pipeline.skippedPackets.video == 0)

        // --- A film whose leading pictures are merely undecodable (not invalid): nothing is skipped
        // for it either, and the first picture is the keyframe in both cases — skipping loses nothing.
        let cleanFilm = makeRig(live: nil)
        try cleanFilm.pipeline.load(url: cleanFile)
        defer { cleanFilm.pipeline.stop() }
        cleanFilm.pipeline.waitForFeedQueue()
        #expect(cleanFilm.pipeline.skippedPackets.video == 0)
        let cleanFilmFirstPicture = try #require(cleanFilm.firstPictureSeconds)
        #expect(abs(cleanFilmFirstPicture - join.keyframeSeconds) < 0.001)
        let cleanLive = makeRig(live: LiveTuning())
        try cleanLive.pipeline.load(url: cleanFile)
        defer { cleanLive.pipeline.stop() }
        cleanLive.pipeline.waitForFeedQueue()
        #expect(cleanLive.pipeline.skippedPackets.video == join.leadingPictures)
        #expect(cleanLive.firstPictureSeconds == cleanFilm.firstPictureSeconds)

        // The switch is the tuning's: a live source that turns the skipping off feeds the decoder everything.
        let notSkipping = makeRig(live: LiveTuning(skipUndecodableBeforeFirstKeyframe: false))
        let alsoRejected = loadError { try notSkipping.pipeline.load(url: damagedFile) }
        defer { notSkipping.pipeline.stop() }
        #expect(alsoRejected?.code == swift_AVERROR_INVALIDDATA())
        #expect(notSkipping.pipeline.skippedPackets.video == 0)
    }

    @Test("After the first keyframe a decode error is an error, live or film")
    func afterTheFirstKeyframeADecodeErrorIsAnErrorLikeForAFilm() throws {
        let join = try makeJoin()
        // The third picture after the keyframe cannot be decoded (the keyframe is video PES number
        // `leadingPictures` of the joined stream).
        var damaged = join.stream
        try damaged.breakVideoSlice(inPES: join.leadingPictures + 3)
        let damagedFile = try damaged.write()
        let cleanFile = try join.stream.write()
        defer { for file in [damagedFile, cleanFile] { try? FileManager.default.removeItem(at: file) } }

        // The control: undamaged, the joined stream plays to its end with nothing wrong, live or not —
        // so the failures below are the damaged picture's.
        for tuning in [LiveTuning?.some(LiveTuning()), nil] {
            let rig = makeRig(live: tuning)
            try rig.pipeline.load(url: cleanFile)
            defer { rig.pipeline.stop() }
            playToTheEnd(rig)
            #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
            #expect(rig.timeline.pendingBoundary != nil, "the clean stream did not play to its end")
            // The skipping ended at the keyframe: every picture after it was decoded.
            #expect(rig.pipeline.skippedPackets.video == (tuning == nil ? 0 : join.leadingPictures))
        }

        // The damaged one: the same error with the tuning as without, and not a silent skip.
        for tuning in [LiveTuning?.some(LiveTuning()), nil] {
            let rig = makeRig(live: tuning)
            try rig.pipeline.load(url: damagedFile)
            defer { rig.pipeline.stop() }
            playToTheEnd(rig)
            #expect(rig.pipeline.state == .failed, "a damaged picture after the keyframe was passed over")
            let failure = rig.pipeline.failureError as? FFmpegError
            #expect(failure?.code == swift_AVERROR_INVALIDDATA(), "\(String(describing: rig.pipeline.failureError))")
            #expect(failure?.operation.contains("video") == true)
            #expect(rig.pipeline.skippedPackets.video == (tuning == nil ? 0 : join.leadingPictures))
        }
    }

    // MARK: - The audio join

    /// Matroska with AC-3 in it (`h264_ac3_51_20s.mkv`), the blocks of the audio
    /// track torn in the place the test says: the first two bytes of a block
    /// are the AC-3 sync word, and `FF FF` is what a block looks like to the
    /// decoder when the join landed in the middle of a frame. Matroska because
    /// it hands the decoder every block as it is; a transport stream's AC-3
    /// is re-framed by libavformat's parser, which drops what it cannot sync on.
    /// How a frame of the fixture is damaged.
    private enum FrameDamage: CaseIterable, CustomStringConvertible {
        /// The AC-3 sync word is overwritten: a frame cut in the middle, what a join lands on. libavcodec finds no
        /// frame in the packet and answers `AVERROR_INVALIDDATA` ("frame sync error").
        case tornSyncWord
        /// The frame-size code in the header names a frame far shorter than the packet (192 bytes where the fixture's
        /// packets hold 896): what a bit error in that field makes. libavcodec decodes the "short" frame, finds 704
        /// trailing bytes, takes them for a dependent frame, and fails on their header with the AC-3 parser's own
        /// verdict, **-0x1030c0a = -16976906 - the code of the device log (A2)**: FFmpeg 8.1.2's `ac3_decode_frame`
        /// returns that parser error untranslated.
        case shortenedFrameSize
        /// Bytes 24 to 47 of the frame - past the sync word, the CRC, the stream information and the first block's
        /// header - are inverted: the frame is found, its header is read, and the audio blocks are what is wrong.
        /// libavcodec conceals that (a log line, "error decoding the audio block", and a frame of repeated sound), so
        /// nothing needs to be thrown away for it; the test that uses it says so.
        case bodyBytesInverted

        var description: String {
            switch self {
            case .tornSyncWord: return "torn sync word"
            case .shortenedFrameSize: return "shortened frame size"
            case .bodyBytesInverted: return "inverted bytes in the body"
            }
        }
    }

    /// The fixture's AC-3 frames, with the frames of `blocks` damaged as `damage` says. The audio is track 2 of a
    /// Matroska file: a SimpleBlock is `A3 <size> 82 <timecode:2> <flags:1>` and then the frame, whose first two
    /// bytes are the AC-3 sync word `0B 77`; Matroska because it hands the decoder every block as it is (a transport
    /// stream's AC-3 is re-framed by libavformat's parser, which drops what it cannot sync on).
    private func damagedAC3File<Blocks: Sequence>(blocks: Blocks, damage: FrameDamage) throws -> URL where Blocks.Element == Int {
        var bytes = [UInt8](try Data(contentsOf: fixture("h264_ac3_51_20s.mkv")))
        var blockStarts: [Int] = []
        for index in 4..<(bytes.count - 1)
        where bytes[index] == 0x0B && bytes[index + 1] == 0x77 && bytes[index - 1] == 0x80 && bytes[index - 4] == 0x82 {
            blockStarts.append(index)
        }
        try #require(blockStarts.count == 625, "the fixture has 625 AC-3 blocks (20 s of 32 ms frames)")
        for block in blocks {
            let frame = blockStarts[block]
            switch damage {
            case .tornSyncWord:
                bytes[frame] = 0xFF
                bytes[frame + 1] = 0xFF
            case .shortenedFrameSize:
                // Byte 4 of the frame: the sample-rate code in the top two bits, the frame-size code in the low six.
                // The fixture's is 22 (224 kbit/s, 896 bytes at 48 kHz); 4 is 48 kbit/s, 192 bytes.
                bytes[frame + 4] = (bytes[frame + 4] & 0xC0) | 0x04
            case .bodyBytesInverted:
                for offset in 24..<48 { bytes[frame + offset] ^= 0xFF }
            }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("prismcore-live-\(UUID().uuidString).mkv")
        try Data(bytes).write(to: url)
        return url
    }

    /// The same file with the sync word of some AC-3 frames overwritten with `FF FF`, which is what a block looks like
    /// to the decoder when the join landed in the middle of a frame.
    private func tornAC3File<Blocks: Sequence>(blocks: Blocks) throws -> URL where Blocks.Element == Int {
        try damagedAC3File(blocks: blocks, damage: .tornSyncWord)
    }

    /// The audio buffers the renderer was given, in order: where each one starts and ends, in seconds.
    private func audioBuffers(of rig: Rig) -> [(start: Double, end: Double)] {
        rig.audio.enqueued.map { buffer in
            let start = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer))
            let rate = CMSampleBufferGetFormatDescription(buffer)
                .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mSampleRate } ?? 48_000
            return (start, start + Double(CMSampleBufferGetNumSamples(buffer)) / rate)
        }
    }

    /// What the host was told, in order (libav's own lines left out).
    private func events(of rig: Rig) -> EventLog {
        let log = EventLog()
        rig.pipeline.onLiveEvent = { log.record($0) }
        return log
    }

    @Test("Audio the decoder rejects at the join is dropped only for a live source")
    func anInvalidAudioFrameAtTheJoinIsDroppedOnlyForALiveSource() throws {
        let torn = try tornAC3File(blocks: 0..<1)
        defer { try? FileManager.default.removeItem(at: torn) }

        let live = makeRig(live: LiveTuning())
        try live.pipeline.load(url: torn)
        defer { live.pipeline.stop() }
        playToTheEnd(live)
        #expect(live.pipeline.state != .failed, "\(String(describing: live.pipeline.failureError))")
        #expect(live.pipeline.skippedPackets.audio == 1)
        #expect(live.pipeline.liveCounters.discardedAudioPackets == 0, "the join's drop is the join's, not the counter of the packets thrown away after it")
        #expect(live.pipeline.skippedPackets.video == 0, "this source starts on a keyframe")
        #expect(!live.audio.enqueued.isEmpty, "the audio after the torn frame must play")
        #expect(live.timeline.pendingBoundary != nil, "the stream did not play to its end")

        // The film: the same file, and the same frame ends the load.
        let film = makeRig(live: nil)
        let rejected = loadError { try film.pipeline.load(url: torn) }
        defer { film.pipeline.stop() }
        #expect(rejected?.code == swift_AVERROR_INVALIDDATA(), "\(String(describing: rejected))")
        #expect(rejected?.operation.contains("audio") == true)
        #expect(film.pipeline.skippedPackets.audio == 0)
    }

    @Test("After the audio has started, an invalid frame is an error for a film")
    func afterTheAudioHasStartedAnInvalidFrameIsAnErrorForAFilm() throws {
        // The tenth block of 625: long after the decoder produced its first buffer.
        // (A *live* source throws it away and plays on - `aTornAudioFrameAfterTheJoinIsThrownAwayForALiveSource`.)
        let torn = try tornAC3File(blocks: 10..<11)
        defer { try? FileManager.default.removeItem(at: torn) }

        let rig = makeRig(live: nil)
        let early = loadError { try rig.pipeline.load(url: torn) }
        defer { rig.pipeline.stop() }
        if early == nil { playToTheEnd(rig) }
        let failure = early ?? (rig.pipeline.failureError as? FFmpegError)
        #expect(rig.pipeline.state == .failed, "a torn frame after the audio had started was passed over")
        #expect(failure?.code == swift_AVERROR_INVALIDDATA(), "\(String(describing: failure))")
        #expect(failure?.operation.contains("audio") == true)
        #expect(rig.pipeline.skippedPackets.audio == 0, "nothing is dropped once the audio has started")
        #expect(rig.pipeline.liveCounters == .zero, "a film counts nothing")
    }

    // MARK: - After the join: a packet the audio decoder cannot decode is thrown away, within a budget

    @Test("A frame the audio decoder rejects after the audio has started is thrown away, counted and told, and a live stream plays on")
    func aTornAudioFrameAfterTheJoinIsThrownAwayForALiveSource() throws {
        // INVALIDDATA (no frame in the packet) and the AC-3 parser's own verdict (the device log's code): the same treatment.
        for damage in [FrameDamage.tornSyncWord, .shortenedFrameSize] {
            let file = try damagedAC3File(blocks: 10..<11, damage: damage)
            defer { try? FileManager.default.removeItem(at: file) }

            let rig = makeRig(live: LiveTuning())
            let told = events(of: rig)
            try rig.pipeline.load(url: file)
            defer { rig.pipeline.stop() }
            playToTheEnd(rig)

            #expect(rig.pipeline.state != .failed, "\(damage): \(String(describing: rig.pipeline.failureError))")
            #expect(rig.timeline.pendingBoundary != nil, "\(damage): the stream did not play to its end")
            #expect(rig.pipeline.liveCounters.discardedAudioPackets == 1, "\(damage)")
            #expect(rig.pipeline.skippedPackets.audio == 0, "\(damage): the join dropped nothing: this is not its counter")
            let lines = told.events.compactMap { event -> (total: Int, corrupt: Bool)? in
                if case .audioPacketDiscarded(let total, _, let corrupt) = event { return (total, corrupt) }
                return nil
            }
            #expect(lines.count == 1, "\(damage): the first discard is told, once: \(told.events)")
            #expect(lines.first?.total == 1, "\(damage)")
            #expect(lines.first?.corrupt == false, "\(damage): the demuxer did not flag this packet: the file's bytes are what is wrong")
        }
    }

    @Test("The sound after a thrown-away frame stays where the stream put it: the hole is silence, the sound does not slide towards the picture")
    func theAudioTimelineKeepsItsPlaceAcrossAThrownAwayFrame() throws {
        let intact = makeRig(live: LiveTuning())
        try intact.pipeline.load(url: fixture("h264_ac3_51_20s.mkv"))
        defer { intact.pipeline.stop() }
        playToTheEnd(intact)
        let reference = audioBuffers(of: intact)
        try #require(reference.count > 600, "the untouched stream's sound: \(reference.count) buffers")

        for damage in [FrameDamage.tornSyncWord, .shortenedFrameSize] {
            let file = try damagedAC3File(blocks: 10..<11, damage: damage)
            defer { try? FileManager.default.removeItem(at: file) }
            let rig = makeRig(live: LiveTuning())
            try rig.pipeline.load(url: file)
            defer { rig.pipeline.stop() }
            playToTheEnd(rig)
            let buffers = audioBuffers(of: rig)

            #expect(rig.pipeline.liveCounters.discardedAudioPackets == 1, "\(damage)")
            #expect(buffers.count == reference.count - 1, "\(damage): one frame of 625 is missing: \(buffers.count) of \(reference.count)")
            guard buffers.count == reference.count - 1 else { continue }
            // Everywhere the buffers abut, as they did, except at the one hole - and that is one frame (1536 samples = 32 ms) long.
            let joints = zip(buffers, buffers.dropFirst()).map { $1.start - $0.end }
            let holes = joints.filter { abs($0) > 0.0005 }
            #expect(holes.count == 1, "\(damage): the joints that are not seamless: \(holes)")
            #expect(abs((holes.first ?? 0) - 0.032) < 0.0005, "\(damage): the hole: \(String(describing: holes.first)) s")
            // The sound starts where it did and ends where it did: what comes after the hole was not moved by it.
            #expect(abs(buffers[0].start - reference[0].start) < 0.0005, "\(damage)")
            #expect(abs(buffers[buffers.count - 1].end - reference[reference.count - 1].end) < 0.0005,
                    "\(damage): the end of the sound moved by \(buffers[buffers.count - 1].end - reference[reference.count - 1].end) s")
        }
    }

    @Test("A join that dropped a frame and, later, a frame thrown away after it keep their own counters")
    func theJoinsDropAndTheLaterDiscardAreCountedApart() throws {
        let torn = try tornAC3File(blocks: [0, 10])
        defer { try? FileManager.default.removeItem(at: torn) }
        let rig = makeRig(live: LiveTuning())
        try rig.pipeline.load(url: torn)
        defer { rig.pipeline.stop() }
        playToTheEnd(rig)
        #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
        #expect(rig.pipeline.skippedPackets.audio == 1, "the join's")
        #expect(rig.pipeline.liveCounters.discardedAudioPackets == 1, "the one after it")
    }

    @Test("A stream that loses more than 64 audio packets within ten seconds ends with the decoder's own error, as it did before")
    func tooManyTornAudioFramesWithinTenSecondsEndTheStreamLikeBefore() throws {
        // 70 in a row from the tenth block on: on the real clock all of them go by in a fraction of a second. The failure is
        // the decoder's own error, whichever it is: INVALIDDATA, or the AC-3 parser's verdict (the code of the device log).
        for (damage, code) in [(FrameDamage.tornSyncWord, swift_AVERROR_INVALIDDATA()), (.shortenedFrameSize, Int32(-16_976_906))] {
            let file = try damagedAC3File(blocks: 10..<80, damage: damage)
            defer { try? FileManager.default.removeItem(at: file) }
            let rig = makeRig(live: LiveTuning())
            let told = events(of: rig)
            let early = loadError { try rig.pipeline.load(url: file) }
            defer { rig.pipeline.stop() }
            if early == nil { playToTheEnd(rig) }
            let failure = early ?? (rig.pipeline.failureError as? FFmpegError)
            #expect(rig.pipeline.state == .failed, "\(damage): a stream that loses 70 packets in a row played on")
            #expect(failure?.code == code, "\(damage): \(String(describing: failure))")
            #expect(failure?.operation.contains("audio") == true, "\(damage)")
            #expect(rig.pipeline.liveCounters.discardedAudioPackets == 64, "\(damage): 64 were thrown away, the 65th ended it")
            #expect(rig.pipeline.skippedPackets.audio == 0, "\(damage)")
            #expect(!rig.audio.enqueued.isEmpty, "\(damage): the sound before the damage reached the renderer")
            // The host was told twice: of the first packet thrown away, and - with the count as it stood - of the one that ended the stream
            // (all 70 went by within a fraction of a second: no other line is due).
            let lines = told.events.compactMap { event -> (total: Int, since: Int)? in
                if case .audioPacketDiscarded(let total, let since, _) = event { return (total, since) }
                return nil
            }
            #expect(lines.map(\.total) == [1, 64], "\(damage): total and ms since the start of what was told: \(lines)")
        }
    }

    @Test("The 65th lost packet ends the stream even when no packet follows it, and 64 lost packets at the very end of the stream do not")
    func theBudgetEdgeHoldsAtTheVeryEndOfTheStream() throws {
        // The packet that goes over the budget is the one that ends the stream - not the packet after it. In the long run of 70 above a late end
        // would go unseen (the next block would end it); here the 65th lost packet is the LAST block of the file, so nothing follows it and
        // nothing can end the stream later: either the 65th ends it, or the stream ends in peace. (The mutant that stores the verdict and
        // throws it only at the next packet is what this is for.)
        for (damage, code) in [(FrameDamage.tornSyncWord, swift_AVERROR_INVALIDDATA()), (.shortenedFrameSize, Int32(-16_976_906))] {
            let sixtyFive = try damagedAC3File(blocks: 560..<625, damage: damage)
            let sixtyFour = try damagedAC3File(blocks: 561..<625, damage: damage)
            defer { for url in [sixtyFive, sixtyFour] { try? FileManager.default.removeItem(at: url) } }

            let over = makeRig(live: LiveTuning())
            let told = events(of: over)
            let overEarly = loadError { try over.pipeline.load(url: sixtyFive) }
            defer { over.pipeline.stop() }
            if overEarly == nil { playToTheEnd(over) }
            let failure = overEarly ?? (over.pipeline.failureError as? FFmpegError)
            #expect(over.pipeline.state == .failed, "\(damage): 65 packets lost in a row, the 65th the last of the stream: it did not end the stream")
            #expect(failure?.code == code, "\(damage): \(String(describing: failure))")
            #expect(over.pipeline.liveCounters.discardedAudioPackets == 64, "\(damage): the 65th is not thrown away, it ends the stream")
            // The packet that ends the stream is told, with the count as it stood: the first one and that one.
            let lines = told.events.compactMap { event -> Int? in
                if case .audioPacketDiscarded(let total, _, _) = event { return total }
                return nil
            }
            #expect(lines == [1, 64], "\(damage): what was told: \(lines)")

            let within = makeRig(live: LiveTuning())
            let withinEarly = loadError { try within.pipeline.load(url: sixtyFour) }
            defer { within.pipeline.stop() }
            #expect(withinEarly == nil, "\(damage): \(String(describing: withinEarly))")
            if withinEarly == nil { playToTheEnd(within) }
            #expect(within.pipeline.state != .failed, "\(damage): 64 lost packets at the end are within the budget: \(String(describing: within.pipeline.failureError))")
            #expect(within.timeline.pendingBoundary != nil, "\(damage): the end of the stream was reached")
            #expect(within.pipeline.liveCounters.discardedAudioPackets == 64, "\(damage)")
        }
    }

    @Test("The AC-3 parser's verdict is thrown away only after the join of a live stream: at the join and in a film it ends the load as before")
    func theParsersVerdictIsToleratedOnlyAfterTheJoinOfALiveStream() throws {
        let atTheJoin = try damagedAC3File(blocks: 0..<1, damage: .shortenedFrameSize)
        let later = try damagedAC3File(blocks: 10..<11, damage: .shortenedFrameSize)
        defer { for url in [atTheJoin, later] { try? FileManager.default.removeItem(at: url) } }

        // At the join the tolerance is for the one code it always had (INVALIDDATA): this verdict ends the load, as in 1.7.8.
        let join = makeRig(live: LiveTuning())
        let joinEarly = loadError { try join.pipeline.load(url: atTheJoin) }
        defer { join.pipeline.stop() }
        if joinEarly == nil { playToTheEnd(join) }
        let joinFailure = joinEarly ?? (join.pipeline.failureError as? FFmpegError)
        #expect(join.pipeline.state == .failed, "the join passed over a verdict it never tolerated")
        #expect(joinFailure?.code == -16_976_906, "\(String(describing: joinFailure))")
        #expect(join.pipeline.skippedPackets.audio == 0)
        #expect(join.pipeline.liveCounters.discardedAudioPackets == 0)

        // A film: the same frame later in the file is the same error, and counts nothing.
        let film = makeRig(live: nil)
        let filmEarly = loadError { try film.pipeline.load(url: later) }
        defer { film.pipeline.stop() }
        if filmEarly == nil { playToTheEnd(film) }
        let filmFailure = filmEarly ?? (film.pipeline.failureError as? FFmpegError)
        #expect(film.pipeline.state == .failed, "a film passed over a frame its decoder refused")
        #expect(filmFailure?.code == -16_976_906, "\(String(describing: filmFailure))")
        #expect(film.pipeline.liveCounters == .zero)
    }

    @Test("The budget and the lines told to the host follow the pipeline's own clock: 70 lost packets, each eleven seconds after the one before, end nothing and are all told")
    func theBudgetAndTheLinesFollowTheClockOfThePipeline() throws {
        // The clock is the real one plus a jump of eleven seconds that the test adds each time the host is told of a packet thrown away
        // (the news is delivered on the feed queue itself, before the next packet is read): the packets are lost in a row, but on the
        // clock of the pipeline each of them comes eleven seconds after the one before.
        final class Jumps: @unchecked Sendable {
            private let lock = NSLock()
            private var nanoseconds: UInt64 = 0
            var value: UInt64 { lock.withLock { nanoseconds } }
            func add(_ more: UInt64) { lock.withLock { nanoseconds += more } }
        }
        final class Told: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: [(total: Int, since: Int)] = []
            func add(_ total: Int, _ since: Int) { lock.withLock { stored.append((total, since)) } }
            var all: [(total: Int, since: Int)] { lock.withLock { stored } }
        }
        let jumps = Jumps()
        var timing = SoftwarePlaybackPipeline.Timing.real
        timing.now = { DispatchTime.now().uptimeNanoseconds &+ jumps.value }

        let file = try tornAC3File(blocks: 10..<80)
        defer { try? FileManager.default.removeItem(at: file) }
        let rig = makeRig(live: LiveTuning(), timing: timing)
        let told = Told()
        rig.pipeline.onLiveEvent = { event in
            if case .audioPacketDiscarded(let total, let since, _) = event {
                told.add(total, since)
                jumps.add(11_000_000_000)
            }
        }
        try rig.pipeline.load(url: file)
        defer { rig.pipeline.stop() }
        playToTheEnd(rig)

        #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
        #expect(rig.pipeline.liveCounters.discardedAudioPackets == 70, "none of them is too many when they are eleven seconds apart")
        // One line for each (a line is due when the last one is ten seconds old), with the count as it stood...
        #expect(told.all.map(\.total) == Array(1...70), "\(told.all.map(\.total))")
        // ...and each one eleven seconds - and the few milliseconds the machine took - after the one before.
        let gaps = zip(told.all, told.all.dropFirst()).map { $1.since - $0.since }
        #expect(gaps.allSatisfy { $0 >= 11_000 && $0 < 12_000 }, "\(gaps)")
    }

    @Test("A frame damaged inside its audio blocks - found, read, and wrong - does not end a live stream")
    func aFrameDamagedInsideItsBlocksDoesNotEndALiveStream() throws {
        let damaged = try damagedAC3File(blocks: 10..<11, damage: .bodyBytesInverted)
        defer { try? FileManager.default.removeItem(at: damaged) }
        let rig = makeRig(live: LiveTuning())
        try rig.pipeline.load(url: damaged)
        defer { rig.pipeline.stop() }
        playToTheEnd(rig)
        // (What libavcodec does with such a frame - conceal it or refuse it - is its business; what is asked here is that the
        // stream does not end for it. The line below is for the person reading the run.)
        print("damaged frame: state \(rig.pipeline.state), failure \(String(describing: rig.pipeline.failureError)), discarded \(rig.pipeline.liveCounters.discardedAudioPackets), buffers \(rig.audio.enqueued.count)")
        #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
        #expect(rig.timeline.pendingBoundary != nil, "the stream did not play to its end")
    }

    @Test("A stream whose audio keeps being rejected is not a join and fails")
    func anAudioStreamThatKeepsBeingRejectedStopsBeingTolerated() throws {
        // 70 torn blocks in a row, more than a join can cost.
        let torn = try tornAC3File(blocks: 0..<70)
        defer { try? FileManager.default.removeItem(at: torn) }

        let live = makeRig(live: LiveTuning())
        let early = loadError { try live.pipeline.load(url: torn) }
        defer { live.pipeline.stop() }
        if early == nil { playToTheEnd(live) }
        let failure = early ?? (live.pipeline.failureError as? FFmpegError)
        #expect(live.pipeline.state == .failed, "audio that is never accepted played on, silently")
        #expect(failure?.code == swift_AVERROR_INVALIDDATA(), "\(String(describing: failure))")
        // It gave up at the bound, not before: 64 packets dropped, the 65th is the error.
        #expect(live.pipeline.skippedPackets.audio == 64)
        #expect(live.pipeline.liveCounters.discardedAudioPackets == 0, "a join that gave up is not a stream whose audio has started: the packet after the bound is the error")
        #expect(live.audio.enqueued.isEmpty)
    }

    @Test("A packet the audio decoder rejects is dropped only when the caller is joining")
    func anUndecodableAudioPacketIsDroppedOnlyWhenTheCallerIsJoining() throws {
        let probed = try SourceProbe.open(url: fixture("h264_ac3_30s.ts"))
        defer { withExtendedLifetime(probed) {} }
        let context = try #require(probed.peekContextForTesting())
        let audioIndex = try #require((0..<Int(context.pointee.nb_streams)).first {
            context.pointee.streams[$0]!.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
        })
        let stream = try #require(context.pointee.streams[audioIndex])
        let decoder = try SoftwareAudioDecoder(codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base)
        defer { decoder.close() }

        func garbage() throws -> UnsafeMutablePointer<AVPacket> {
            let packet = try #require(av_packet_alloc())
            try #require(av_new_packet(packet, 64) >= 0)
            memset(packet.pointee.data, 0xFF, 64)
            return packet
        }
        var emitted = 0
        var bad: UnsafeMutablePointer<AVPacket>? = try garbage()
        defer { av_packet_free(&bad) }

        // Tolerated: dropped, and said so.
        let dropped = try decoder.decode(bad, emit: { _ in emitted += 1 }, tolerateUndecodable: true)
        #expect(dropped)
        #expect(emitted == 0)
        // Not tolerated (a film, a stream that has started): the very same packet is an error.
        do {
            try decoder.decode(bad, emit: { _ in emitted += 1 })
            Issue.record("an undecodable packet was accepted without the tolerance")
        } catch let error as FFmpegError {
            #expect(error.code == swift_AVERROR_INVALIDDATA())
        }
        #expect(emitted == 0)

        // The tolerance is not "drop everything": a good packet decodes, and is not reported as dropped.
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        var decodedAGoodOne = false
        while !decodedAGoodOne, av_read_frame(context, packet) >= 0 {
            defer { av_packet_unref(packet) }
            guard Int(packet!.pointee.stream_index) == audioIndex else { continue }
            let droppedGoodOne = try decoder.decode(packet, emit: { _ in emitted += 1 }, tolerateUndecodable: true)
            #expect(!droppedGoodOne)
            decodedAGoodOne = emitted > 0
        }
        #expect(decodedAGoodOne)
        // …and the tolerance still covers the tear once the decoder has started: it is the caller's flag, not the decoder's state.
        let droppedAgain = try decoder.decode(bad, emit: { _ in emitted += 1 }, tolerateUndecodable: true)
        #expect(droppedAgain)
    }

    @Test("The decoder hands back the error of a packet it cannot decode - and notes the hole in its clock - instead of throwing it; a good packet decodes as before")
    func theDecoderReturnsTheErrorOfAnUndecodablePacketAndNotesTheHole() throws {
        let probed = try SourceProbe.open(url: fixture("h264_ac3_30s.ts"))
        defer { withExtendedLifetime(probed) {} }
        let context = try #require(probed.peekContextForTesting())
        let audioIndex = try #require((0..<Int(context.pointee.nb_streams)).first {
            context.pointee.streams[$0]!.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
        })
        let stream = try #require(context.pointee.streams[audioIndex])
        let decoder = try SoftwareAudioDecoder(codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base)
        defer { decoder.close() }

        var emitted = 0
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        // A few good ones first, so that the decoder has started and its clock is anchored and predicting.
        var goodOnes = 0
        while goodOnes < 3, av_read_frame(context, packet) >= 0 {
            defer { av_packet_unref(packet) }
            guard Int(packet!.pointee.stream_index) == audioIndex else { continue }
            let rejected = try decoder.decodeDiscardingUndecodable(packet, emit: { _ in emitted += 1 })
            #expect(rejected == nil, "a good packet is not rejected: \(String(describing: rejected))")
            goodOnes += 1
        }
        try #require(emitted >= 3)
        let before = decoder.clockState
        #expect(before.isAnchored)

        var bad: UnsafeMutablePointer<AVPacket>? = try #require(av_packet_alloc())
        defer { av_packet_free(&bad) }
        try #require(av_new_packet(bad, 64) >= 0)
        memset(bad!.pointee.data, 0xFF, 64)
        let emittedBefore = emitted
        let rejection = try decoder.decodeDiscardingUndecodable(bad, emit: { _ in emitted += 1 })
        #expect(rejection?.code == swift_AVERROR_INVALIDDATA(), "\(String(describing: rejection))")
        #expect(rejection?.operation.contains("audio") == true)
        #expect(emitted == emittedBefore, "nothing came out of the packet")
        let after = decoder.clockState
        #expect(after.nextSample == before.nextSample, "a packet that said nothing about its length leaves the count where it was")
        #expect(after != before, "...but the clock was told that a packet is missing there")

        // A packet that states its length (32 ms: one AC-3 frame, in the stream's time base) is a hole of 1536 samples at 48 kHz:
        // the count moves on by it, so that a buffer without a timestamp of its own is stamped behind the hole.
        #expect(decoder.outputFormat.sampleRate == 48_000, "the fixture's sound is 48 kHz")
        var long: UnsafeMutablePointer<AVPacket>? = try #require(av_packet_alloc())
        defer { av_packet_free(&long) }
        try #require(av_new_packet(long, 64) >= 0)
        memset(long!.pointee.data, 0xFF, 64)
        long!.pointee.duration = av_rescale_q(1536, AVRational(num: 1, den: 48_000), stream.pointee.time_base)
        let beforeLong = decoder.clockState
        let rejectionOfTheLong = try decoder.decodeDiscardingUndecodable(long, emit: { _ in emitted += 1 })
        #expect(rejectionOfTheLong?.code == swift_AVERROR_INVALIDDATA(), "\(String(describing: rejectionOfTheLong))")
        #expect(decoder.clockState.nextSample == beforeLong.nextSample + 1536, "the hole is 1536 samples: \(beforeLong.nextSample) -> \(decoder.clockState.nextSample)")
    }

    @Test("Whatever is wrong with an AC-3 frame, the audio decoder decodes it or refuses it with an error that is content - and the device log's code is one")
    func aDamagedAudioFrameIsDecodedOrRejectedAsContentAndNothingElseComesOut() throws {
        for damage in FrameDamage.allCases {
            // Every one of the 625 frames of the file, damaged.
            let file = try damagedAC3File(blocks: 0..<625, damage: damage)
            defer { try? FileManager.default.removeItem(at: file) }
            let probed = try SourceProbe.open(url: file)
            defer { withExtendedLifetime(probed) {} }
            let context = try #require(probed.peekContextForTesting())
            let audioIndex = try #require((0..<Int(context.pointee.nb_streams)).first {
                context.pointee.streams[$0]!.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
            })
            let stream = try #require(context.pointee.streams[audioIndex])
            let decoder = try SoftwareAudioDecoder(codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base)
            defer { decoder.close() }

            var packet = av_packet_alloc()
            defer { av_packet_free(&packet) }
            var frames = 0
            var buffers = 0
            var refusals: [Int32: Int] = [:]
            while av_read_frame(context, packet) >= 0 {
                defer { av_packet_unref(packet) }
                guard Int(packet!.pointee.stream_index) == audioIndex else { continue }
                frames += 1
                do {
                    try decoder.decode(packet, emit: { _ in buffers += 1 })
                } catch let error as FFmpegError {
                    refusals[error.code, default: 0] += 1
                }
            }
            print("damage '\(damage)': \(frames) frames, \(buffers) buffers out, refused with \(refusals.sorted { $0.key < $1.key })")
            #expect(frames == 625, "\(damage)")
            let notContent = refusals.filter { !SoftwareAudioDecoder.isUndecodableContent($0.key) }
            #expect(notContent.isEmpty, "\(damage): errors that are not content came out of damaged frames: \(notContent)")
            switch damage {
            case .tornSyncWord:
                #expect(refusals[swift_AVERROR_INVALIDDATA(), default: 0] > 600, "\(damage): \(refusals)")
            case .shortenedFrameSize:
                #expect(refusals[-16_976_906, default: 0] > 600, "this damage is meant to reproduce the code of the device log; it came out as \(refusals)")
            case .bodyBytesInverted:
                // Whatever libavcodec does with it, this test only shows (the print above) and that nothing but content comes out.
                #expect(buffers > 0, "\(damage)")
            }
        }
    }

    // MARK: - The decoder's settings

    @Test("The live tuning reaches the video decoder, a film's decoder is configured as before")
    func theLiveTuningIsAppliedToTheVideoDecoderAndNotToAFilm() throws {
        let probed = try SourceProbe.open(url: fixture("h264_aac.mkv"))
        defer { withExtendedLifetime(probed) {} }
        let context = try #require(probed.peekContextForTesting())
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let stream = try #require(context.pointee.streams[Int(index)])

        func decoder(_ live: LiveTuning?, hardware: Bool = false) throws -> SoftwareVideoDecoder {
            try SoftwareVideoDecoder(
                codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base,
                averageFrameRate: stream.pointee.avg_frame_rate, allowHardware: hardware, live: live
            )
        }

        // A film: no reorder-delay switch, no slice threads, a route description as it always read.
        let film = try decoder(nil)
        defer { film.close() }
        let filmSettings = try #require(film.contextSettings)
        #expect(!filmSettings.lowDelay)
        #expect(filmSettings.activeThreadType & FF_THREAD_SLICE == 0)
        #expect(film.routeDescription == "h264 → libavcodec (CPU, one conversion copy per frame)")

        // Live, on the CPU: decoded without reorder delay, on two slice threads.
        let live = try decoder(LiveTuning())
        defer { live.close() }
        let liveSettings = try #require(live.contextSettings)
        #expect(liveSettings.lowDelay)
        #expect(liveSettings.activeThreadType == FF_THREAD_SLICE)
        #expect(liveSettings.threadCount == 2)
        #expect(live.routeDescription == "h264 → libavcodec (CPU, one conversion copy per frame) [low delay, 2 slice threads]")

        // The values are the tuning's, and each switch is its own.
        let threads = try decoder(LiveTuning(lowDelayDecode: false, cpuSliceThreads: 3))
        defer { threads.close() }
        #expect(threads.contextSettings?.lowDelay == false)
        #expect(threads.contextSettings?.threadCount == 3)
        let plain = try decoder(LiveTuning(lowDelayDecode: false, cpuSliceThreads: 0))
        defer { plain.close() }
        #expect(plain.contextSettings?.lowDelay == false)
        #expect(plain.contextSettings?.activeThreadType != FF_THREAD_SLICE)
        #expect(plain.routeDescription == film.routeDescription)

        // On the VideoToolbox route (where the machine has one) the CPU keeps its single thread:
        // the low-delay flag applies, the slice threads do not.
        let hardware = try decoder(LiveTuning(), hardware: true)
        defer { hardware.close() }
        if hardware.route == .videoToolboxZeroCopy {
            #expect(hardware.contextSettings?.lowDelay == true)
            #expect(hardware.contextSettings?.activeThreadType != FF_THREAD_SLICE)
            #expect(hardware.routeDescription == "h264 → videotoolbox (zero-copy) [low delay]")
        }
    }

    @Test("Low-delay decode gives the renderer the same pictures in the same order on a stream with B-frames")
    func lowDelayDecodeKeepsTheOrderAndTheNumberOfThePictures() throws {
        let url = try fixture("h264_ac3_30s.ts")

        // The precondition: this stream IS reordered (a picture is shown after one that is decoded after it:
        // its PTS differs from its DTS), so a decoder told to output without waiting for a B-frame has
        // something to get wrong — in a stream without them the check below would pass for any setting.
        //
        // What this does NOT show: the fixture's SPS declares its reorder depth (VUI bitstream_restriction,
        // max_num_reorder_frames = 2), so libavcodec knows it whatever the low-delay flag says — forcing
        // `has_b_frames = 0` in the decoder changes nothing here (tried: this test stays green). What low
        // delay does to a stream that does NOT declare it, the usual broadcast encoder, is for a device run.
        let probed = try SourceProbe.open(url: url)
        let reordered = try withExtendedLifetime(probed) { () throws -> Int in
            let context = try #require(probed.peekContextForTesting())
            let video = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
            var packet = av_packet_alloc()
            defer { av_packet_free(&packet) }
            var count = 0
            while av_read_frame(context, packet) >= 0 {
                defer { av_packet_unref(packet) }
                if packet!.pointee.stream_index == video, packet!.pointee.pts != packet!.pointee.dts { count += 1 }
            }
            return count
        }
        try #require(reordered > 100, "the fixture is meant to have B-frames")

        func pictures(_ live: LiveTuning?) throws -> [Double] {
            let rig = makeRig(live: live)
            try rig.pipeline.load(url: url)
            defer { rig.pipeline.stop() }
            playToTheEnd(rig)
            #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
            #expect(rig.timeline.pendingBoundary != nil, "the stream did not play to its end")
            return rig.video.enqueued.map { CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)) }
        }
        let film = try pictures(nil)
        // 24 fps, 30 s: every picture of the stream, in presentation order.
        #expect(film.count == 720)
        #expect(zip(film, film.dropFirst()).allSatisfy { $0 < $1 }, "the film's pictures are not in order")

        // The same stream under the whole tuning, and under low delay alone (no slice threads).
        let live = try pictures(LiveTuning())
        #expect(live == film, "the tuning changed what the renderer was given")
        let lowDelayOnly = try pictures(LiveTuning(cpuSliceThreads: 0))
        #expect(lowDelayOnly == film, "low delay alone changed what the renderer was given")
    }

    @Test("Low-delay decode is asked for H.264 and HEVC and for no other codec: MPEG-2 reads the flag as 'no B-frames'")
    func testLowDelayDecodeIsOnlyAskedForH264AndHEVC() throws {
        let live = LiveTuning()
        #expect(live.lowDelayDecode, "precondition: the measured tuning asks for low delay")

        // The two codecs it is asked for.
        #expect(SoftwareVideoDecoder.wantsLowDelay(codecID: AV_CODEC_ID_H264, live: live))
        #expect(SoftwareVideoDecoder.wantsLowDelay(codecID: AV_CODEC_ID_HEVC, live: live))

        // The others the software path decodes: MPEG-2 (and MPEG-1, which libavcodec decodes with the same
        // code), MPEG-4 part 2, VC-1, VP9, AV1.
        let others: [AVCodecID] = [
            AV_CODEC_ID_MPEG2VIDEO, AV_CODEC_ID_MPEG1VIDEO, AV_CODEC_ID_MPEG4, AV_CODEC_ID_VC1,
            AV_CODEC_ID_VP9, AV_CODEC_ID_AV1,
        ]
        for codec in others {
            #expect(!SoftwareVideoDecoder.wantsLowDelay(codecID: codec, live: live), "\(codecName(codec)) is asked for low delay")
        }

        // A film (no tuning) asks for it for no codec, the two included.
        for codec in [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC] + others {
            #expect(!SoftwareVideoDecoder.wantsLowDelay(codecID: codec, live: nil), "a film asks for low delay for \(codecName(codec))")
        }

        // The control: the same function with the switch off says no where it said yes.
        let off = LiveTuning(lowDelayDecode: false)
        #expect(!SoftwareVideoDecoder.wantsLowDelay(codecID: AV_CODEC_ID_H264, live: off))
        #expect(!SoftwareVideoDecoder.wantsLowDelay(codecID: AV_CODEC_ID_HEVC, live: off))

        // On the real open context (the decoder's own `avcodec_open2`): H.264 and HEVC with the flag, MPEG-2
        // without it — and MPEG-2 still on the tuning's slice threads, which are not the codec's business.
        let h264 = try videoDecoder(codec: AV_CODEC_ID_H264, live: live)
        defer { h264.close() }
        let hevc = try videoDecoder(codec: AV_CODEC_ID_HEVC, live: live)
        defer { hevc.close() }
        let mpeg2 = try videoDecoder(codec: AV_CODEC_ID_MPEG2VIDEO, live: live)
        defer { mpeg2.close() }
        #expect(try #require(h264.contextSettings).lowDelay)
        #expect(try #require(hevc.contextSettings).lowDelay)
        let mpeg2Settings = try #require(mpeg2.contextSettings)
        #expect(!mpeg2Settings.lowDelay)
        #expect(mpeg2Settings.activeThreadType == FF_THREAD_SLICE)
        #expect(mpeg2Settings.threadCount == 2)
        #expect(h264.routeDescription == "h264 → libavcodec (CPU, one conversion copy per frame) [low delay, 2 slice threads]")
        #expect(mpeg2.routeDescription == "mpeg2video → libavcodec (CPU, one conversion copy per frame) [2 slice threads]")
    }

    @Test("The live suffix of the route description is a string made after the open and kept under a lock; its source never reads the codec context")
    func testTheLiveRouteDescriptionDoesNotReadTheCodecContextOffTheFeedQueue() throws {
        let filmLine = "h264 → libavcodec (CPU, one conversion copy per frame)"
        let liveLine = filmLine + " [low delay, 2 slice threads]"

        // A film is the control for everything below: no suffix at any point of its life.
        let film = try videoDecoder(live: nil)
        defer { film.close() }
        #expect(film.routeDescription == filmLine)
        film.close()
        #expect(film.routeDescription == filmLine)

        // Live: the suffix stands once the context is open. The precondition first: the open context holds the
        // configuration the suffix names, so an empty suffix would be a finding and not a coincidence.
        let live = try videoDecoder(live: LiveTuning())
        defer { live.close() }
        let settings = try #require(live.contextSettings)
        #expect(settings.lowDelay)
        #expect(settings.activeThreadType == FF_THREAD_SLICE)
        #expect(settings.threadCount == 2)
        #expect(live.routeDescription == liveLine)
        // …and it goes with the context: closed, there is no context (the seam says so) and no suffix.
        live.close()
        #expect(live.contextSettings == nil)
        #expect(live.routeDescription == filmLine)

        // The reopen on the CPU after a VideoToolbox failure (where this machine has VideoToolbox to fail): the
        // hardware context's suffix is replaced by the CPU context's — made anew by the reopen, not left over.
        // A live source whose hardware decode fails before its first picture gets the hardware once more first
        // (`recoverFromHardwareFailure`), so the reopen on the CPU is what the second failure brings.
        let hardware = try videoDecoder(live: LiveTuning(), hardware: true)
        defer { hardware.close() }
        if hardware.route == .videoToolboxZeroCopy {
            #expect(hardware.routeDescription == "h264 → videotoolbox (zero-copy) [low delay]")
            var broken = av_packet_alloc()
            defer { av_packet_free(&broken) }
            try FFmpegError.check(av_new_packet(broken, 64), "av_new_packet")
            memset(broken!.pointee.data, 0xFF, 64)
            try hardware.decode(broken, emit: { _ in })
            // What the rest stands on: the first failure was the retry (it happened, and the owner is asked to
            // join again), and the context it made is a hardware one, with the hardware's own description.
            #expect(hardware.consumeRejoin(), "the broken packet did not fail the hardware decode: the retry was not reached")
            #expect(hardware.route == .videoToolboxZeroCopy)
            #expect(hardware.routeDescription == "h264 → videotoolbox (zero-copy) [low delay]")
            try hardware.decode(broken, emit: { _ in })
            #expect(hardware.route == .softwareCopy, "the second broken packet did not fail the hardware decode: the reopen was not reached")
            #expect(hardware.routeDescription == liveLine)
        }

        // What no behaviour test can show: that no other thread reads the context. The source is scanned for it —
        // neither property behind `routeDescription` may mention the context, the seam that dereferences it, or a
        // pointee. (What the scan cannot see: a read through a new helper that one of the two calls. It exists
        // because the first version of this code read the context through the seam, from the host's thread, and
        // a regression of that shape is what it is for.)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/PrismCore/Software/SoftwareVideoDecoder.swift"), encoding: .utf8
        )
        let routeBody = try #require(bodyOfComputedProperty("routeDescription", in: source), "the scan did not find routeDescription: it is looking at the wrong thing")
        let liveBody = try #require(bodyOfComputedProperty("liveDescription", in: source), "the scan did not find liveDescription: it is looking at the wrong thing")
        #expect(routeBody.contains("liveDescription") && liveBody.contains("storedLiveDescription"),
                "the scan found two bodies that are not the ones that build the description")
        #expect(codecContextReads(in: routeBody).isEmpty, "routeDescription reads the codec context: \(codecContextReads(in: routeBody))")
        #expect(codecContextReads(in: liveBody).isEmpty, "liveDescription reads the codec context: \(codecContextReads(in: liveBody))")

        // The control: the same scan finds each way of reading it — the shape `liveDescription` had before
        // (through the seam), and the direct read — and is not fooled by a comment that names them.
        let throughTheSeam = """
            private var liveDescription: String {
                guard live != nil, let settings = contextSettings else { return "" }
                return settings.lowDelay ? " [low delay]" : ""
            }
            """
        let direct = """
            var routeDescription: String {
                guard let context = codecContext else { return "" }
                return context.pointee.flags & AV_CODEC_FLAG_LOW_DELAY != 0 ? "low delay" : ""
            }
            """
        let onlyInAComment = """
            var routeDescription: String {
                // never codecContext.pointee, nor contextSettings, from here
                return liveDescription
            }
            """
        #expect(codecContextReads(in: try #require(bodyOfComputedProperty("liveDescription", in: throughTheSeam))) == ["contextSettings"])
        #expect(codecContextReads(in: try #require(bodyOfComputedProperty("routeDescription", in: direct))) == ["codecContext", ".pointee"])
        #expect(codecContextReads(in: try #require(bodyOfComputedProperty("routeDescription", in: onlyInAComment))).isEmpty)
    }

    // MARK: - The whole join

    @Test("A channel joined mid-GOP and mid-frame starts at its first keyframe through the relay")
    func aChannelJoinedMidGOPAndMidFrameStartsAtItsFirstKeyframeThroughTheRelay() async throws {
        let join = try makeJoin()
        var stream = join.stream
        try stream.tearAudioFrame(inPES: 0)
        let (origin, url) = try await relay(of: stream)
        defer { origin.stop() }

        let probed = try await SourceProbe.openDetached(url: url, live: LiveTuning())
        let rig = makeRig(live: LiveTuning())
        try rig.pipeline.load(probed: probed)
        defer { rig.pipeline.stop() }
        playToTheEnd(rig)

        #expect(rig.pipeline.state != .failed, "\(String(describing: rig.pipeline.failureError))")
        #expect(rig.timeline.pendingBoundary != nil, "the channel did not play to its end")
        #expect(rig.seeks.results.isEmpty)
        #expect(origin.requests.count == 1)
        #expect(rig.pipeline.skippedPackets.video == join.leadingPictures)
        #expect(rig.pipeline.skippedPackets.audio == 1)
        let rigFirstPicture = try #require(rig.firstPictureSeconds)
        #expect(abs(rigFirstPicture - join.keyframeSeconds) < 0.001)
        #expect(!rig.audio.enqueued.isEmpty)
    }

    // MARK: - A film is a film

    @Test("A film load is unchanged without a live tuning")
    func testAFilmLoadIsUnchangedWithoutLiveTuning() throws {
        // The options of the open: see `theOptionsOfAnOpenCarryTheLiveCapsOnlyForALiveSource`; a film on an
        // input that cannot seek, in `testALiveInputThatCannotSeekIsNeitherRewoundNorOpenedTwice`; a film
        // that starts mid-GOP with a picture the decoder rejects, in
        // `testPacketsBeforeTheFirstKeyframeAreSkippedOnlyForALiveSource`. Here the ordinary load, and a
        // film that starts mid-GOP without one.
        let url = try fixture("h264_multi_audio.mkv")

        // The options of a film's open: the dictionary of e9b8d37, entry by entry and in order — with the
        // parameter left out and with `nil` said, which is the same thing.
        let expected = [
            "protocol_whitelist=file,http,tcp", "max_redirects=0",
            "reconnect=1", "reconnect_streamed=1",
            "probesize=4194304", "analyzeduration=2000000",
        ]
        var left = SourceOpenTuning.makeOptions(httpHeaders: [:])
        defer { av_dict_free(&left) }
        var said = SourceOpenTuning.makeOptions(httpHeaders: [:], live: nil)
        defer { av_dict_free(&said) }
        #expect(entries(of: left) == expected)
        #expect(entries(of: said) == expected)

        // A film on a file, adopted from its probe: rewound once to the head, the best audio stream,
        // nothing skipped, a video decoder configured as it always was.
        let probed = try SourceProbe.open(url: url)
        let rig = makeRig(live: nil)
        try rig.pipeline.load(probed: probed)
        defer { rig.pipeline.stop() }
        rig.pipeline.waitForFeedQueue()
        #expect(rig.seeks.results.count == 1)
        #expect(rig.seeks.results.first.map { $0 >= 0 } == true)
        #expect(rig.pipeline.selectedAudioStreamIndex == 1)
        #expect(rig.pipeline.skippedPackets.video == 0)
        #expect(rig.pipeline.skippedPackets.audio == 0)
        #expect(rig.pipeline.routeDescription.hasPrefix("h264 → libavcodec (CPU, one conversion copy per frame); aac"))
        #expect(!rig.pipeline.routeDescription.contains("["))
        #expect(!rig.video.enqueued.isEmpty)
        #expect(rig.pipeline.state == .paused)

        // The same film opened by the pipeline itself (no probe to adopt): nothing to rewind, the same
        // picture, the same route.
        let own = makeRig(live: nil)
        try own.pipeline.load(url: url)
        defer { own.pipeline.stop() }
        own.pipeline.waitForFeedQueue()
        #expect(own.seeks.results.isEmpty)
        #expect(own.pipeline.selectedAudioStreamIndex == 1)
        #expect(own.pipeline.routeDescription == rig.pipeline.routeDescription)
        #expect(own.firstPictureSeconds == rig.firstPictureSeconds)
        #expect(own.pipeline.skippedPackets.video == 0 && own.pipeline.skippedPackets.audio == 0)

        // A film that starts mid-GOP (a recording cut out of a channel): the decoder is fed from its first
        // packet on, as it always was — the six pictures in front of the keyframe are not skipped, because
        // skipping belongs to a live tuning and to nothing else. With the tuning, on the same bytes, they
        // are: that is what makes the zero a finding.
        let cut = try makeJoin()
        let cutFile = try cut.stream.write()
        defer { try? FileManager.default.removeItem(at: cutFile) }
        let cutFilm = makeRig(live: nil)
        try cutFilm.pipeline.load(url: cutFile)
        defer { cutFilm.pipeline.stop() }
        cutFilm.pipeline.waitForFeedQueue()
        #expect(cutFilm.pipeline.skippedPackets.video == 0)
        let cutLive = makeRig(live: LiveTuning())
        try cutLive.pipeline.load(url: cutFile)
        defer { cutLive.pipeline.stop() }
        cutLive.pipeline.waitForFeedQueue()
        #expect(cutLive.pipeline.skippedPackets.video == cut.leadingPictures)

        // The same film with a tuning is not the same load — which is what makes the sameness above a finding:
        // its decoder reports the low-delay, slice-threaded configuration.
        let tunedProbed = try SourceProbe.open(url: url)
        let tuned = makeRig(live: LiveTuning())
        try tuned.pipeline.load(probed: tunedProbed)
        defer { tuned.pipeline.stop() }
        #expect(tuned.pipeline.routeDescription.contains("[low delay, 2 slice threads]"))
    }
}
