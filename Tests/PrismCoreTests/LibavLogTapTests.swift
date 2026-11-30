import Testing
import Foundation
import Libavutil
import Libavcodec
import Libavformat
@testable import PrismCore

// MARK: - Doubles

/// libav's level, by hand: what a tap sets, in order, and what it reads. libav starts a
/// process at `AV_LOG_INFO`.
final class LibavTestLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var level: Int32
    private var sets: [Int32] = []

    init(_ level: Int32 = AV_LOG_INFO) { self.level = level }

    var control: LibavLogTap.LevelControl {
        LibavLogTap.LevelControl(
            get: { self.lock.withLock { self.level } },
            set: { value in self.lock.withLock { self.level = value; self.sets.append(value) } }
        )
    }

    /// The level now.
    var current: Int32 { lock.withLock { level } }
    /// Every level the tap set, in order.
    var history: [Int32] { lock.withLock { sets } }
}

/// A monotonic clock, in nanoseconds, that moves when the test says so.
final class LibavTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 5_000_000_000_000

    var now: @Sendable () -> UInt64 { { self.lock.withLock { self.nanoseconds } } }

    func advance(seconds: Double) {
        lock.withLock { nanoseconds += UInt64(seconds * 1_000_000_000) }
    }
}

/// A libav context that says what the test wants it to be called: the first field of
/// any libav context is a pointer to its `AVClass`, which holds the class name and the
/// function that gives a context's own name - which is all the tap reads.
final class LibavTestContext: @unchecked Sendable {
    let name: String
    private let nameStorage: UnsafeMutablePointer<CChar>
    private let classPointer: UnsafeMutablePointer<AVClass>
    private let box: UnsafeMutablePointer<UnsafePointer<AVClass>?>

    init(_ name: String) {
        self.name = name
        nameStorage = strdup(name)
        classPointer = UnsafeMutablePointer<AVClass>.allocate(capacity: 1)
        classPointer.initialize(to: AVClass())
        classPointer.pointee.class_name = UnsafePointer(nameStorage)
        classPointer.pointee.item_name = { context in
            context?.assumingMemoryBound(to: UnsafePointer<AVClass>.self).pointee.pointee.class_name
        }
        classPointer.pointee.version = Int32((LIBAVUTIL_VERSION_MAJOR << 16) | (LIBAVUTIL_VERSION_MINOR << 8) | LIBAVUTIL_VERSION_MICRO)
        box = UnsafeMutablePointer<UnsafePointer<AVClass>?>.allocate(capacity: 1)
        box.initialize(to: UnsafePointer(classPointer))
    }

    deinit {
        free(nameStorage)
        classPointer.deallocate()
        box.deallocate()
    }

    var pointer: UnsafeMutableRawPointer { UnsafeMutableRawPointer(box) }
}

/// A real libav context - a decoder's, a demuxer's - so that a name the tap lists is
/// shown to be the one libav gives the thing it is meant for.
final class LibavRealContext: @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer
    private let release: () -> Void

    private init(_ pointer: UnsafeMutableRawPointer, release: @escaping () -> Void) {
        self.pointer = pointer
        self.release = release
    }

    deinit { release() }

    static func decoder(_ name: String) -> LibavRealContext? {
        guard let codec = avcodec_find_decoder_by_name(name), let context = avcodec_alloc_context3(codec) else { return nil }
        return LibavRealContext(UnsafeMutableRawPointer(context)) {
            var freeing: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&freeing)
        }
    }

    static func decoder(_ id: AVCodecID) -> LibavRealContext? {
        guard let codec = avcodec_find_decoder(id), let context = avcodec_alloc_context3(codec) else { return nil }
        return LibavRealContext(UnsafeMutableRawPointer(context)) {
            var freeing: UnsafeMutablePointer<AVCodecContext>? = context
            avcodec_free_context(&freeing)
        }
    }

    /// The context libavformat reads a channel with. `format` nil: a format context that
    /// has been given no format yet, which libav calls by its class name.
    static func demuxer(_ format: String?) -> LibavRealContext? {
        guard let context = avformat_alloc_context() else { return nil }
        if let format { context.pointee.iformat = av_find_input_format(format) }
        return LibavRealContext(UnsafeMutableRawPointer(context)) { avformat_free_context(context) }
    }
}

/// A `va_list` for `arguments`, the way C's `printf` wants them: an `Int32` is a `%d`, and a
/// Swift `String` - which is not a C string when it is passed as a variadic argument, and
/// reads as garbage for a `%s` - is made into one for the length of the call.
func withLibavVaList<Result>(_ arguments: [CVarArg], _ body: (CVaListPointer) -> Result) -> Result {
    var copies: [UnsafeMutablePointer<CChar>] = []
    defer { for copy in copies { free(copy) } }
    let converted: [CVarArg] = arguments.map { argument in
        guard let string = argument as? String, let copy = strdup(string) else { return argument }
        copies.append(copy)
        return copy
    }
    return withVaList(converted, body)
}

extension LibavLogTap {
    /// One message the way `av_log` hands it to a callback, to this tap directly.
    func say(_ level: Int32, _ message: String, from context: UnsafeMutableRawPointer? = nil, _ arguments: CVarArg...) {
        withLibavVaList(arguments) { list in
            message.withCString { handle(context, level, $0, list) }
        }
    }

    /// The text of every line waiting in the ring, oldest first.
    var pendingTexts: [String] { pending.map(\.text) }
}

/// `av_log` as a host's libav code calls it, to whatever callback libav has: Swift cannot
/// call the variadic one, `av_vlog` is what it forwards to.
func libavLog(_ level: Int32, _ message: String, from context: UnsafeMutableRawPointer? = nil, _ arguments: CVarArg...) {
    withLibavVaList(arguments) { list in
        message.withCString { av_vlog(context, level, $0, list) }
    }
}

/// What a closure that other threads call saw, safe to read afterwards.
final class LibavTestRecord<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func add(_ value: Value) { lock.withLock { stored.append(value) } }
    var values: [Value] { lock.withLock { stored } }
}

// MARK: - The tap and the scope

/// The libav log tap (`LibavLogTap`) and one live pipeline's scope of it
/// (`LibavPipelineScope`), without a pipeline: what the callback keeps and drops, how
/// the level follows the windows, what a host is told.
///
/// Almost every test here makes a tap of its own with a level of its own
/// (`LibavTestLevel`) and speaks to it directly: libav's callback and level are one
/// pointer and one number for the whole process, and other suites run live pipelines
/// next to this one. The tests of the real callback say so (`...Process...`), keep to
/// lines at `WARNING` and worse (which libav's level never filters) and read what
/// they sent from the tap's observer, not from the ring another pipeline may drain.
@Suite("libav log tap", .serialized, .timeLimit(.minutes(2)))
struct LibavLogTapTests {

    private struct Rig {
        let tap: LibavLogTap
        let level: LibavTestLevel
        let clock: LibavTestClock
        let scope: LibavPipelineScope
    }

    /// A tap with a level of its own, and one scope that has begun (the tap is
    /// listening, libav is at `VERBOSE`).
    private func listeningRig(begin: Bool = true) -> Rig {
        let level = LibavTestLevel()
        let tap = LibavLogTap(levels: level.control)
        let clock = LibavTestClock()
        let scope = LibavPipelineScope(tap: tap)
        if begin { scope.begin(now: clock.now) }
        return Rig(tap: tap, level: level, clock: clock, scope: scope)
    }

    private func texts(_ events: [LiveEvent]) -> [String] {
        events.compactMap { event in
            if case .libavMessage(_, let text) = event { return text }
            return nil
        }
    }

    // MARK: - The filters

    @Test("The level decides first: a line above libav's level is dropped, one at it is kept, and the first seconds of a start move the level")
    func testTheLevelFilter() {
        let rig = listeningRig()
        let h264 = LibavTestContext("h264")
        // The precondition: the start's window has put libav at VERBOSE.
        #expect(rig.level.current == AV_LOG_VERBOSE)

        rig.tap.say(AV_LOG_TRACE, "trace", from: h264.pointer)
        rig.tap.say(AV_LOG_DEBUG, "debug", from: h264.pointer)
        rig.tap.say(AV_LOG_VERBOSE, "verbose", from: h264.pointer)
        rig.tap.say(AV_LOG_INFO, "info", from: h264.pointer)
        rig.tap.say(AV_LOG_WARNING, "warning", from: h264.pointer)
        rig.tap.say(AV_LOG_ERROR, "error", from: h264.pointer)
        #expect(rig.tap.pendingTexts == ["[h264] verbose", "[h264] info", "[h264] warning", "[h264] error"])

        // After the window (libav is back at WARNING) the same listed context keeps only
        // what a warning is.
        _ = rig.scope.forward()
        rig.clock.advance(seconds: 10)
        _ = rig.scope.forward()
        #expect(rig.level.current == AV_LOG_WARNING)
        rig.tap.say(AV_LOG_VERBOSE, "verbose again", from: h264.pointer)
        rig.tap.say(AV_LOG_INFO, "info again", from: h264.pointer)
        rig.tap.say(AV_LOG_WARNING, "warning again", from: h264.pointer)
        rig.tap.say(AV_LOG_FATAL, "fatal again", from: h264.pointer)
        rig.tap.say(AV_LOG_PANIC, "panic again", from: h264.pointer)
        #expect(rig.tap.pendingTexts == ["[h264] warning again", "[h264] fatal again", "[h264] panic again"])

        // libav's colour bits ride in the level's second byte, and QUIET is not a message.
        _ = rig.scope.forward()
        rig.tap.say(AV_LOG_WARNING | (134 << 8), "in colour", from: h264.pointer)
        rig.tap.say(AV_LOG_QUIET, "", from: h264.pointer)
        #expect(rig.tap.pending == [LibavLogLine(level: AV_LOG_WARNING, text: "[h264] in colour")])
    }

    @Test("Above a warning only the contexts on the list speak: h264, hevc, videotoolbox, mpegts, mp2, ac3, aac")
    func testTheClassFilter() {
        let rig = listeningRig()
        let listed = ["h264", "hevc", "h264_mp4toannexb", "videotoolbox", "hevc_videotoolbox", "mpegts", "mp2float", "mp2", "ac3", "aac", "aac_latm"]
        let unlisted = ["tcp", "http", "hls", "file", "AVFormatContext", "vp9", "swscaler", "matroska,webm", "AVHWDeviceContext"]

        for name in listed {
            let context = LibavTestContext(name)
            rig.tap.say(AV_LOG_VERBOSE, "said at verbose", from: context.pointer)
        }
        #expect(rig.tap.pendingTexts == listed.map { "[\($0)] said at verbose" }, "a listed context was dropped")

        for name in unlisted {
            let context = LibavTestContext(name)
            rig.tap.say(AV_LOG_VERBOSE, "said at verbose", from: context.pointer)
            rig.tap.say(AV_LOG_INFO, "said at info", from: context.pointer)
        }
        // And one with no context at all (libav says "general log" with NULL).
        rig.tap.say(AV_LOG_VERBOSE, "said at verbose by nobody")
        #expect(rig.tap.pending.count == listed.count, "an unlisted context spoke above a warning: \(rig.tap.pendingTexts)")

        // The counter-proof: a warning from an unlisted context is kept - the list is for what is said
        // above a warning, and a warning is what is wrong.
        let tcp = LibavTestContext("tcp")
        rig.tap.say(AV_LOG_WARNING, "a warning from tcp", from: tcp.pointer)
        #expect(rig.tap.pendingTexts.last == "[tcp] a warning from tcp")
    }

    @Test("A line with an address, a path or a credential in it is dropped whole, at any level, and a line without one is kept")
    func testTheAddressFilter() {
        let rig = listeningRig()
        let h264 = LibavTestContext("h264")
        let unsafe = [
            "Connection to tcp://192.168.1.5:8096 failed",
            "Will reconnect at http://example.com/stream.ts",
            "Cannot open https://tv.example.org/Videos/1/stream?api_key=abc",
            "error talking to 127.0.0.1:8096",
            "error talking to LOCALHOST",
            "peer 10.0.0.7 reset the connection",
            "peer 255.255.255.255 reset the connection",
            "header X-Emby-Token was refused",
            "the api_key was refused", "the ApiKey was refused", "invalid TOKEN", "bad password",
            "Authorization missing",
            "cannot read /Users/someone/Movies/x.ts", "cannot read /private/var/mobile/x.ts", "cannot read /tmp/x.ts",
            "cannot read /var/folders/x", "cannot read /Volumes/disk/x", "cannot read /Library/x", "cannot read /Applications/x",
        ]
        for text in unsafe {
            rig.tap.say(AV_LOG_ERROR, "%s", from: h264.pointer, text)
        }
        #expect(rig.tap.pending.isEmpty, "kept: \(rig.tap.pendingTexts)")
        #expect(rig.tap.counters.droppedByContent == unsafe.count)

        // The counter-proof: lines of the same kind that hold none of it are kept - libav's own versions
        // and layouts are dotted numbers too, and are not addresses.
        let safe = [
            "Failed setup for format videotoolbox_vld: hwaccel initialisation returned error.",
            "error while decoding MB 12 7, bytestream -3",
            "libavutil 60.26.102 is in use",
            "layout 5.1(side) at 48000 Hz",
            "a version 1.2.3.4.5 is not an address",
            "999.1.1.1 is not one either",
        ]
        for text in safe {
            rig.tap.say(AV_LOG_ERROR, "%s", from: h264.pointer, text)
        }
        #expect(rig.tap.pendingTexts == safe.map { "[h264] \($0)" })
    }

    @Test("The formatter is not called for a line that is dropped before it, and is for one that is kept")
    func testTheFormatterIsNotCalledForADroppedLine() {
        let rig = listeningRig(begin: false)
        let h264 = LibavTestContext("h264")
        let tcp = LibavTestContext("tcp")

        // Nobody is listening yet (no live pipeline has begun): not even a warning is formatted.
        rig.tap.say(AV_LOG_ERROR, "nobody listens", from: h264.pointer)
        #expect(rig.tap.counters.formatted == 0)

        rig.scope.begin(now: rig.clock.now)
        // Dropped by the level, by the class, and by the level of a context with none.
        rig.tap.say(AV_LOG_TRACE, "trace", from: h264.pointer)
        rig.tap.say(AV_LOG_DEBUG, "debug", from: h264.pointer)
        rig.tap.say(AV_LOG_VERBOSE, "an unlisted class", from: tcp.pointer)
        rig.tap.say(AV_LOG_INFO, "an unlisted class", from: tcp.pointer)
        rig.tap.say(AV_LOG_VERBOSE, "no class at all")
        #expect(rig.tap.counters.formatted == 0, "the formatter ran for a line that was dropped before it")

        // The counter-proof: a line that gets through is the only kind that is formatted.
        rig.tap.say(AV_LOG_VERBOSE, "a listed class", from: h264.pointer)
        rig.tap.say(AV_LOG_WARNING, "a warning from anyone", from: tcp.pointer)
        #expect(rig.tap.counters.formatted == 2)
        #expect(rig.tap.counters.kept == 2)

        // A line that holds an address is formatted (there is no knowing before) and then dropped.
        rig.tap.say(AV_LOG_ERROR, "at http://host/", from: h264.pointer)
        #expect(rig.tap.counters.formatted == 3)
        #expect(rig.tap.counters.droppedByContent == 1)
        #expect(rig.tap.counters.kept == 2)

        // Nobody listens any more once the scope has ended.
        _ = rig.scope.end()
        rig.tap.say(AV_LOG_ERROR, "after the end", from: h264.pointer)
        #expect(rig.tap.counters.formatted == 3)
    }

    @Test("What is kept is one line of plain text: the class in front, no pointer, no line break, no control character, no more than a bound")
    func testTheShapeOfAKeptLine() {
        let rig = listeningRig()
        let h264 = LibavTestContext("h264")
        rig.tap.say(AV_LOG_WARNING, "Failed setup for format %s: code %d\n", from: h264.pointer, "videotoolbox_vld", Int32(-12909))
        rig.tap.say(AV_LOG_WARNING, "tab\there\r\nand a second line\n\n", from: h264.pointer)
        rig.tap.say(AV_LOG_WARNING, "caf\u{00E9} is not ASCII", from: h264.pointer)
        rig.tap.say(AV_LOG_WARNING, "%s", from: h264.pointer, String(repeating: "x", count: 600))
        rig.tap.say(AV_LOG_WARNING, "   padded   ", from: h264.pointer)
        rig.tap.say(AV_LOG_WARNING, "\n", from: h264.pointer)

        let texts = rig.tap.pendingTexts
        #expect(texts.first == "[h264] Failed setup for format videotoolbox_vld: code -12909")
        #expect(texts[1] == "[h264] tab here  and a second line")
        #expect(texts[2] == "[h264] caf?? is not ASCII")
        #expect(texts[3].count == LibavLogTap.maxTextBytes && texts[3].hasSuffix("..."))
        #expect(texts[4] == "[h264] padded")
        #expect(texts.count == 5, "an empty line was kept: \(texts)")
        // libav's own prefix is `[h264 @ 0x600001234560] `: nothing of it is in what is kept.
        #expect(texts.allSatisfy { !$0.contains("0x") && !$0.contains(" @ ") && !$0.contains("\n") })
        // A context with no name is a line with no prefix.
        rig.tap.say(AV_LOG_ERROR, "no context")
        #expect(rig.tap.pendingTexts.last == "no context")
    }

    // MARK: - The ring

    @Test("The ring holds 24 lines and drops the newest after that, and takes lines again once it is drained")
    func testTheRingIsBounded() {
        let rig = listeningRig()
        let h264 = LibavTestContext("h264")
        for number in 0..<100 {
            rig.tap.say(AV_LOG_WARNING, "line number %d", from: h264.pointer, Int32(number))
        }
        #expect(LibavLogTap.ringCapacity == 24)
        #expect(rig.tap.pending.count == 24)
        #expect(rig.tap.pendingTexts.first == "[h264] line number 0")
        #expect(rig.tap.pendingTexts.last == "[h264] line number 23")
        #expect(rig.tap.counters.kept == 24)
        #expect(rig.tap.counters.droppedFull == 76)

        // The counter-proof: draining empties it, in order, and it takes lines again.
        var drained: [LibavLogLine] = []
        rig.tap.drain(into: &drained)
        #expect(drained.count == 24)
        #expect(drained.map(\.text) == (0..<24).map { "[h264] line number \($0)" })
        #expect(rig.tap.pending.isEmpty)
        rig.tap.say(AV_LOG_WARNING, "after the drain", from: h264.pointer)
        #expect(rig.tap.pendingTexts == ["[h264] after the drain"])

        // A ring that has wrapped round keeps its order.
        for number in 0..<20 { rig.tap.say(AV_LOG_WARNING, "wrapped %d", from: h264.pointer, Int32(number)) }
        rig.tap.drain(into: &drained)
        #expect(drained.count == 21)
        for number in 0..<10 { rig.tap.say(AV_LOG_WARNING, "again %d", from: h264.pointer, Int32(number)) }
        rig.tap.drain(into: &drained)
        #expect(drained.map(\.text) == (0..<10).map { "[h264] again \($0)" })
    }

    // MARK: - What the host is told

    @Test("A line that is the same as the one before is told once, with a count behind it; the same line later is told again")
    func testIdenticalConsecutiveLinesAreCollapsedWithACount() {
        let rig = listeningRig()
        let h264 = LibavTestContext("h264")
        let ac3 = LibavTestContext("ac3")
        func say(_ text: String, _ context: LibavTestContext = h264, level: Int32 = AV_LOG_WARNING) {
            rig.tap.say(level, "%s", from: context.pointer, text)
        }

        // Three of A, then B, then A twice: the first of each run is told at once, the run's count when it ends.
        say("A"); say("A"); say("A"); say("B"); say("A"); say("A")
        let first = rig.scope.forward()
        #expect(texts(first) == ["[h264] A", "previous line repeated 2 more times", "[h264] B", "[h264] A"])
        // The run of A that is not over is told when it is: at the next line that differs, or at the end.
        say("A")
        say("C")
        let second = rig.scope.forward()
        #expect(texts(second) == ["previous line repeated 2 more times", "[h264] C"])
        #expect(second.first == .libavMessage(level: AV_LOG_WARNING, text: "previous line repeated 2 more times"))

        // The same text at another level, or from another context, is another line.
        say("C", level: AV_LOG_ERROR)
        say("C", ac3)
        #expect(texts(rig.scope.forward()) == ["[h264] C", "[ac3] C"])

        // A run that is split between two passes of the feed loop is one run.
        say("D")
        #expect(texts(rig.scope.forward()) == ["[h264] D"])
        say("D"); say("D")
        #expect(rig.scope.forward().isEmpty)
        say("E")
        #expect(texts(rig.scope.forward()) == ["previous line repeated 2 more times", "[h264] E"])

        // A run still open when the pipeline ends is told then, and a single repeat says "time".
        say("E")
        #expect(rig.scope.forward().isEmpty)
        #expect(texts(rig.scope.end()) == ["previous line repeated 1 more time"])
    }

    @Test("A pipeline tells its host at most twelve lines, the first twelve")
    func testAtMostTwelveEventsPerPipeline() {
        let rig = listeningRig()
        let h264 = LibavTestContext("h264")
        for number in 0..<20 { rig.tap.say(AV_LOG_WARNING, "line %d", from: h264.pointer, Int32(number)) }
        let first = rig.scope.forward()
        #expect(LibavPipelineScope.maxEvents == 12)
        #expect(texts(first) == (0..<12).map { "[h264] line \($0)" })
        #expect(rig.scope.snapshot.emitted == 12)
        #expect(rig.scope.snapshot.suppressed == 8)

        // The counter-proof: before the twelfth they all came, one at a time.
        for number in 20..<30 { rig.tap.say(AV_LOG_WARNING, "line %d", from: h264.pointer, Int32(number)) }
        #expect(rig.scope.forward().isEmpty)
        #expect(rig.scope.end().isEmpty)
        #expect(rig.scope.snapshot.emitted == 12)
        #expect(rig.scope.snapshot.suppressed == 18)

        // The count of a run is an event like the rest: it takes the place of a line.
        let counting = listeningRig()
        for number in 0..<11 { counting.tap.say(AV_LOG_WARNING, "line %d", from: h264.pointer, Int32(number)) }
        for _ in 0..<5 { counting.tap.say(AV_LOG_WARNING, "line 10", from: h264.pointer) }
        counting.tap.say(AV_LOG_WARNING, "one more", from: h264.pointer)
        let told = texts(counting.scope.forward())
        #expect(told.count == 12)
        #expect(told.last == "previous line repeated 5 more times")
    }

    // MARK: - The level

    @Test("libav's level is VERBOSE for the first ten seconds of a start and WARNING after them - on the clock the pipeline gives")
    func testTheLevelGoesBackToWarningAfterTenSeconds() {
        let rig = listeningRig(begin: false)
        #expect(rig.level.current == AV_LOG_INFO, "the precondition: libav's own level, not touched yet")
        rig.scope.begin(now: rig.clock.now)
        #expect(rig.level.current == AV_LOG_VERBOSE)
        #expect(rig.scope.snapshot.windowOpen)

        rig.clock.advance(seconds: 9.999)
        _ = rig.scope.forward()
        #expect(rig.level.current == AV_LOG_VERBOSE, "the window closed before its ten seconds were over")
        #expect(rig.tap.openWindows == 1)

        rig.clock.advance(seconds: 0.001)
        _ = rig.scope.forward()
        #expect(rig.level.current == AV_LOG_WARNING, "the window did not close at ten seconds")
        #expect(rig.tap.openWindows == 0)
        #expect(!rig.scope.snapshot.windowOpen)
        // Still registered: the tap goes on keeping warnings until the pipeline ends.
        #expect(rig.tap.activeScopes == 1)
        let h264 = LibavTestContext("h264")
        rig.tap.say(AV_LOG_ERROR, "late news", from: h264.pointer)
        #expect(texts(rig.scope.forward()) == ["[h264] late news"])
        // The window is closed once: more passes change nothing.
        let sets = rig.level.history.count
        _ = rig.scope.forward()
        #expect(rig.level.history.count == sets)

        // The end of a scope whose window is over leaves the level where it is and the tap deaf.
        _ = rig.scope.end()
        #expect(rig.level.current == AV_LOG_WARNING)
        #expect(rig.tap.activeScopes == 0)
        #expect(rig.tap.openWindows == 0)
    }

    @Test("The end of a scope puts the level back to WARNING when its window is still open, and a second end changes nothing")
    func testTheLevelGoesBackToWarningAtTheEnd() {
        let rig = listeningRig()
        let h264 = LibavTestContext("h264")
        #expect(rig.level.current == AV_LOG_VERBOSE)
        rig.tap.say(AV_LOG_ERROR, "the reason", from: h264.pointer)
        rig.clock.advance(seconds: 3)

        // The end hands over what was said last, and the level goes back.
        #expect(texts(rig.scope.end()) == ["[h264] the reason"])
        #expect(rig.level.current == AV_LOG_WARNING)
        #expect(rig.tap.activeScopes == 0)
        #expect(rig.tap.openWindows == 0)
        #expect(rig.scope.snapshot.ended)

        // Idempotent: a failure and then the teardown.
        let sets = rig.level.history
        rig.tap.say(AV_LOG_ERROR, "after the end", from: h264.pointer)
        #expect(rig.scope.end().isEmpty)
        #expect(rig.scope.forward().isEmpty)
        #expect(rig.level.history == sets)
        #expect(rig.tap.activeScopes == 0)
        #expect(rig.tap.openWindows == 0)
    }

    @Test("Two starts that overlap share the level: it goes back to WARNING when the last window is over, not the first")
    func testTheLevelOfTwoOverlappingScopes() {
        let level = LibavTestLevel()
        let tap = LibavLogTap(levels: level.control)
        let clock = LibavTestClock()
        let first = LibavPipelineScope(tap: tap)
        let second = LibavPipelineScope(tap: tap)

        first.begin(now: clock.now)
        clock.advance(seconds: 4)
        second.begin(now: clock.now)
        #expect(tap.activeScopes == 2)
        #expect(tap.openWindows == 2)
        #expect(level.current == AV_LOG_VERBOSE)

        // The first one's ten seconds are over (six seconds into the second's): libav stays at VERBOSE.
        clock.advance(seconds: 6)
        _ = first.forward()
        #expect(!first.snapshot.windowOpen)
        #expect(tap.openWindows == 1)
        #expect(level.current == AV_LOG_VERBOSE, "the first start's window put the level back under the second's")

        // The first one ends (a channel change): still the second's window.
        _ = first.end()
        #expect(tap.activeScopes == 1)
        #expect(level.current == AV_LOG_VERBOSE)

        // The second's own ten seconds.
        clock.advance(seconds: 4)
        _ = second.forward()
        #expect(level.current == AV_LOG_WARNING)
        #expect(tap.openWindows == 0)
        _ = second.end()
        #expect(tap.activeScopes == 0)

        // The other order: the first ends while its window is open, the second's goes on.
        let third = LibavPipelineScope(tap: tap)
        let fourth = LibavPipelineScope(tap: tap)
        third.begin(now: clock.now)
        fourth.begin(now: clock.now)
        _ = third.end()
        #expect(level.current == AV_LOG_VERBOSE, "the end of one start put the level back under the other's window")
        #expect(tap.openWindows == 1)
        _ = fourth.end()
        #expect(level.current == AV_LOG_WARNING)
        #expect(tap.openWindows == 0)
        #expect(tap.activeScopes == 0)
    }

    @Test("A scope that never began changes nothing: not the level, not the count, not what the tap keeps")
    func testAScopeThatNeverBeganIsInert() {
        let rig = listeningRig(begin: false)
        let h264 = LibavTestContext("h264")
        #expect(rig.scope.forward().isEmpty)
        #expect(rig.scope.end().isEmpty)
        #expect(rig.level.history.isEmpty)
        #expect(rig.tap.activeScopes == 0)
        rig.tap.say(AV_LOG_ERROR, "nobody listens", from: h264.pointer)
        #expect(rig.tap.pending.isEmpty)
        #expect(rig.scope.snapshot == LibavPipelineScope.State())
        // And once it has begun, a second begin is not a second registration.
        rig.scope.begin(now: rig.clock.now)
        rig.scope.begin(now: rig.clock.now)
        #expect(rig.tap.activeScopes == 1)
        #expect(rig.tap.openWindows == 1)
    }

    // MARK: - The names libav really gives

    @Test("The contexts a live start logs through are called what the list says: the decoders, the demuxer of a channel; the rest are not")
    func testTheClassNamesAreTheOnesLibavGives() throws {
        let rig = listeningRig()
        func spoke(_ context: LibavRealContext?, _ what: String) throws -> Bool {
            let context = try #require(context, "libav has no \(what) in this build")
            rig.tap.say(AV_LOG_VERBOSE, "a probe", from: context.pointer)
            defer { var ignored: [LibavLogLine] = []; rig.tap.drain(into: &ignored) }
            return !rig.tap.pending.isEmpty
        }
        // The decoders (the context a failing VideoToolbox set-up is logged through is the codec's).
        #expect(try spoke(.decoder("h264"), "h264 decoder"))
        #expect(try spoke(.decoder("hevc"), "hevc decoder"))
        #expect(try spoke(.decoder(AV_CODEC_ID_AC3), "ac3 decoder"))
        #expect(try spoke(.decoder(AV_CODEC_ID_AAC), "aac decoder"))
        #expect(try spoke(.decoder(AV_CODEC_ID_MP2), "mp2 decoder"))
        // The demuxer of a channel.
        #expect(try spoke(.demuxer("mpegts"), "mpegts demuxer"))
        // The counter-proof: other contexts are not on it.
        #expect(try !spoke(.decoder("vp9"), "vp9 decoder"))
        #expect(try !spoke(.decoder(AV_CODEC_ID_MPEG2VIDEO), "mpeg2 decoder"))
        #expect(try !spoke(.demuxer(nil), "format context"))
        #expect(try !spoke(.demuxer("matroska,webm"), "matroska demuxer"))
    }

    @Test("The line this tap exists for: VideoToolbox refused, said by the h264 decoder at warning level, is kept as it is")
    func testTheVideoToolboxRefusalIsKept() throws {
        let rig = listeningRig()
        let decoder = try #require(LibavRealContext.decoder("h264"))
        rig.tap.say(AV_LOG_WARNING, "Failed setup for format %s: hwaccel initialisation returned error.\n",
                    from: decoder.pointer, "videotoolbox_vld")
        rig.tap.say(AV_LOG_ERROR, "VTDecompressionSessionCreate failed (%d)\n", from: decoder.pointer, Int32(-12911))
        #expect(texts(rig.scope.forward()) == [
            "[h264] Failed setup for format videotoolbox_vld: hwaccel initialisation returned error.",
            "[h264] VTDecompressionSessionCreate failed (-12911)",
        ])
    }
}
