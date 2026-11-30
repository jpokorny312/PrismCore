import Foundation
import Libavutil

/// One line libav logged, as the tap keeps it: libav's own level (`AV_LOG_*`) and
/// one line of ASCII text (`[h264] Failed setup for format ...`), with no address,
/// host, path or token in it.
struct LibavLogLine: Equatable, Sendable {
    var level: Int32
    var text: String
}

/// What the tap lets through, and what it never does. Pure: names and bytes in,
/// a verdict out, so that the rules can be tested without a libav callback.
enum LibavLogPolicy {
    /// At and below this level (`AV_LOG_WARNING` and the worse ones) every line is
    /// kept, whichever context said it: a warning is the one thing libav says
    /// about a stream that is wrong.
    static let alwaysLevel: Int32 = AV_LOG_WARNING
    /// What a start's first seconds may hear, from the contexts on the list below
    /// (`AV_LOG_VERBOSE`; libav's `DEBUG` and `TRACE` are never wanted).
    static let windowLevel: Int32 = AV_LOG_VERBOSE

    /// The contexts that may speak above `alwaysLevel`: a context whose name
    /// **contains** one of these (`h264`, `h264_mp4toannexb`, `mp2float`,
    /// `aac_latm`). The decoder that fails to set VideoToolbox up logs as `h264` or
    /// `hevc`; the demuxer of a channel is `mpegts`; the audio of one is `mp2`,
    /// `ac3` or `aac`. Anything else (`tcp`, `http`, `hls`, the format and the
    /// device contexts) says nothing above a warning: it talks about the network
    /// and about files, which is what nothing here may repeat.
    static let verboseClasses = ["h264", "hevc", "videotoolbox", "mpegts", "mp2", "ac3", "aac"]
    private static let verboseClassNeedles: [[CChar]] = verboseClasses.map { Array($0.utf8CString) }

    /// Whether a context called `name` is on the list. Reads the C string in place:
    /// nothing is allocated for a line that is about to be dropped.
    static func classIsListed(_ name: UnsafePointer<CChar>) -> Bool {
        for needle in verboseClassNeedles where strstr(name, needle) != nil { return true }
        return false
    }

    static func classIsListed(_ name: String) -> Bool {
        name.withCString { classIsListed($0) }
    }

    /// What a kept line may never hold, compared without regard to case: a URL, the
    /// machine itself, the words a credential travels under, and the roots of the
    /// paths a file lives under. Defence in depth: the app masks again.
    private static let forbidden: [[UInt8]] = [
        "://", "127.0.0.1", "localhost", "api_key", "apikey", "token", "password",
        "authorization", "mediabrowser", "x-emby",
        "/users/", "/var/", "/private/", "/tmp/", "/volumes/", "/library/", "/applications/",
    ].map { Array($0.utf8) }

    /// Whether the line may be kept: none of the forbidden words, and no dotted
    /// quad of numbers (an IPv4 address) anywhere in it.
    static func isSafe(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for needle in forbidden where contains(bytes, needle) { return false }
        return !containsDottedQuad(bytes)
    }

    static func isSafe(_ text: String) -> Bool {
        Array(text.utf8).withUnsafeBufferPointer { isSafe($0) }
    }

    private static func contains(_ haystack: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        for start in 0...(haystack.count - needle.count) {
            var matches = true
            for offset in 0..<needle.count where lowercased(haystack[start + offset]) != needle[offset] {
                matches = false
                break
            }
            if matches { return true }
        }
        return false
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte + 0x20 : byte
    }

    /// Four groups of one to three digits, each at most 255, joined by dots, that
    /// do not sit inside a longer run of digits and dots (a version string such as
    /// `60.26.102.1.5` is not an address).
    private static func containsDottedQuad(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
        var start = 0
        while start < bytes.count {
            guard isDigit(bytes[start]), start == 0 || !(isDigit(bytes[start - 1]) || bytes[start - 1] == 0x2E) else {
                start += 1
                continue
            }
            var index = start
            var groups = 0
            while groups < 4 {
                var digits = 0
                var value = 0
                while index < bytes.count, isDigit(bytes[index]), digits < 4 {
                    value = value * 10 + Int(bytes[index] - 0x30)
                    digits += 1
                    index += 1
                }
                guard digits >= 1, digits <= 3, value <= 255 else { break }
                groups += 1
                if groups < 4 {
                    guard index < bytes.count, bytes[index] == 0x2E else { break }
                    index += 1
                }
            }
            if groups == 4, !(index < bytes.count && (isDigit(bytes[index]) || bytes[index] == 0x2E)) { return true }
            start += 1
        }
        return false
    }

    /// What is left of a line libav formatted, in place: control characters become
    /// spaces, anything that is not ASCII becomes `?`, the end of the line and the
    /// blanks at its end go, and a line over `limit` bytes ends in `...`.
    /// - Returns: the length of the text now in `bytes`.
    static func sanitize(_ bytes: UnsafeMutablePointer<UInt8>, length: Int, limit: Int) -> Int {
        var end = length
        for index in 0..<end {
            let byte = bytes[index]
            if byte < 0x20 || byte == 0x7F { bytes[index] = 0x20 } else if byte >= 0x80 { bytes[index] = 0x3F }
        }
        while end > 0, bytes[end - 1] == 0x20 { end -= 1 }
        var begin = 0
        while begin < end, bytes[begin] == 0x20 { begin += 1 }
        if begin > 0 {
            for index in begin..<end { bytes[index - begin] = bytes[index] }
            end -= begin
        }
        if end > limit {
            end = limit
            for index in (limit - 3)..<limit { bytes[index] = 0x2E }
        }
        return end
    }
}

/// A tap on libav's log, for the Live-TV start: the text libavcodec and libavformat
/// write about a stream (why VideoToolbox was refused, which packet was corrupt) is
/// a warning in libav's own log that nothing in an app reads, because the app
/// installs no callback and libav's default one writes to a stderr nobody sees.
///
/// **One per process** (`shared`), installed the first time a *live* pipeline
/// starts (`LibavPipelineScope.begin`) and never for a film: `av_log_set_callback`
/// is libav's global, and a film's pipeline has nothing to say through it.
///
/// ## What the callback does, in this order
///
/// It runs on whichever thread libav logged on (the feed queue, a frame-threading
/// decoder's worker, a VideoToolbox thread), possibly many at once, in the middle
/// of a decode. So it is cheap where it can be and never waits for anything:
///
/// 1. **The level, first** (libav's own: `AV_LOG_WARNING`, or `AV_LOG_VERBOSE`
///    while a start's window is open). A line above it is dropped before anything
///    else happens: nothing is read, formatted or allocated for it.
/// 2. **The context's name, second**, for a line above `AV_LOG_WARNING`: only the
///    contexts on `LibavLogPolicy.verboseClasses` may speak there.
/// 3. **Is anyone listening?** (a live pipeline is registered): one short lock.
/// 4. **Only now the formatter** (`av_log_format_line2`, into a buffer on the
///    stack, with no prefix: libav's `[name @ 0x...]` carries a pointer, and the
///    name is put in front by the tap in its own way).
/// 5. The text is made safe (`LibavLogPolicy`): ASCII only, no address, host, path
///    or credential; a line that has one is dropped, not edited.
/// 6. One bounded ring of `ringCapacity` lines takes it, under a lock that is held
///    for the append and for nothing else; **a full ring drops the newest line**
///    (`counters.droppedFull`), because what a start's first lines say is what
///    explains it.
///
/// The callback never logs, never prints, never calls into libav except the
/// formatter (which does not log: it is what libav's own callback formats with),
/// and never calls anything of the host's. The lines leave the ring on the
/// consumer's thread (`drain`), which is the feed queue.
///
/// ## The level
///
/// Raised to `AV_LOG_VERBOSE` while at least one live start is inside its first
/// seconds (`windows`), `AV_LOG_WARNING` otherwise: a count, not a flag, so that
/// two overlapping starts (a channel change) restore it only when the last one's
/// window is over. The scope of one pipeline is `LibavPipelineScope`.
final class LibavLogTap: @unchecked Sendable {

    /// How many lines wait for their consumer.
    static let ringCapacity = 24
    /// The formatter's buffer, on the stack of the callback's thread.
    static let lineCapacity = 512
    /// What is kept of one line, class prefix included.
    static let maxTextBytes = 200

    /// libav's level, behind a seam: the shipping value reads and writes libav's
    /// own, and a tap that is not the process's (a test's) keeps its own number.
    struct LevelControl: @unchecked Sendable {
        var get: @Sendable () -> Int32
        var set: @Sendable (Int32) -> Void

        static let libav = LevelControl(get: { av_log_get_level() }, set: { av_log_set_level($0) })
    }

    /// What the callback did, counted: for tests, and for a host that wants to
    /// know whether its log is complete.
    struct Counters: Equatable, Sendable {
        /// Times the formatter ran. Only a line that passed the level, the class and
        /// "is anyone listening" gets there.
        var formatted = 0
        /// Lines the ring took.
        var kept = 0
        /// Lines dropped because they held an address, a path or a credential.
        var droppedByContent = 0
        /// Lines dropped because the ring was full.
        var droppedFull = 0
    }

    // MARK: - The process's tap

    /// The tap libav's callback is wired to. Made once, on first use: **not** touching
    /// it is "nothing installed": a film's pipeline never does.
    static let shared: LibavLogTap = {
        let tap = LibavLogTap(levels: .libav, isProcessWide: true)
        processWideTap = Unmanaged.passUnretained(tap)
        tap.ensureInstalled()
        return tap
    }()

    /// What libav's callback finds the tap by. Written before the callback is
    /// installed and never again, and not a `static let`, so that the callback
    /// never waits on the lazy initialisation of `shared` (it is already running
    /// inside that initialisation the first time `av_log` is called from the thread
    /// that installs it, and a second thread must not block there either).
    fileprivate nonisolated(unsafe) static var processWideTap: Unmanaged<LibavLogTap>?

    private let levels: LevelControl
    private let isProcessWide: Bool

    init(levels: LevelControl = .libav, isProcessWide: Bool = false) {
        self.levels = levels
        self.isProcessWide = isProcessWide
    }

    /// For tests: while `body` runs, libav's callback hands what it receives to `tap`
    /// instead of the process's tap, so that a test sees the real chain (`av_log`,
    /// the callback, the ring) without the lines of a live pipeline that another suite
    /// is running, and without moving libav's level, which belongs to the whole
    /// process. Put back afterwards. Not for a host.
    static func withProcessCallback<Result>(routedTo tap: LibavLogTap, _ body: () throws -> Result) rethrows -> Result {
        let previous = processWideTap
        processWideTap = Unmanaged.passUnretained(tap)
        av_log_set_callback(libavTapCallback)
        defer { processWideTap = previous }
        return try body()
    }

    /// (Re)install the callback. Called by every scope that begins, not only the
    /// first: libav's callback is one pointer for the whole process, and a library
    /// that is linked next to this one (libmpv, which puts its own in when it starts
    /// and puts the default back when its last player is gone) replaces it. Setting
    /// the same pointer again changes nothing. A tap that is not the process's
    /// installs nothing.
    func ensureInstalled() {
        guard isProcessWide else { return }
        av_log_set_callback(libavTapCallback)
    }

    // MARK: - State (under `lock`)

    private let lock = NSLock()
    /// Live pipelines that have begun and not ended: the callback keeps nothing
    /// while there are none.
    private var scopes = 0
    /// Of those, the ones inside the first seconds of their start.
    private var windows = 0
    private var slots = [LibavLogLine?](repeating: nil, count: LibavLogTap.ringCapacity)
    private var head = 0
    private var stored = 0
    private var storedCounters = Counters()
    private var storedObserver: (@Sendable (LibavLogLine, UInt32) -> Void)?
    private var storedReentrancyProbe: (@Sendable () -> Void)?

    var counters: Counters { lock.withLock { storedCounters } }
    /// Live pipelines registered right now.
    var activeScopes: Int { lock.withLock { scopes } }
    /// Of those, the ones whose window is open: libav is at `VERBOSE` while this is not 0.
    var openWindows: Int { lock.withLock { windows } }
    /// Lines waiting in the ring, oldest first, without taking them. For tests.
    var pending: [LibavLogLine] {
        lock.withLock { (0..<stored).compactMap { slots[(head + $0) % Self.ringCapacity] } }
    }

    /// For tests: told of every line the ring takes, with the Mach thread the
    /// callback ran on, outside the lock.
    var observer: (@Sendable (LibavLogLine, UInt32) -> Void)? {
        get { lock.withLock { storedObserver } }
        set { lock.withLock { storedObserver = newValue } }
    }

    /// For tests: run inside the callback, after the line is formatted and outside the
    /// lock - where a re-entrant `av_log` would come from if something in here made one.
    var reentrancyProbe: (@Sendable () -> Void)? {
        get { lock.withLock { storedReentrancyProbe } }
        set { lock.withLock { storedReentrancyProbe = newValue } }
    }

    // MARK: - Scopes (the level and who is listening)

    /// A live pipeline begins: it is listening, and its first seconds are a window.
    func scopeBegan() {
        lock.withLock {
            scopes += 1
            windows += 1
            applyLevel()
        }
    }

    /// One pipeline's first seconds are over.
    func windowClosed() {
        lock.withLock {
            windows = max(0, windows - 1)
            applyLevel()
        }
    }

    /// A live pipeline has ended (stopped or failed): it is not listening any more,
    /// and its window, if it is still open, closes with it.
    func scopeEnded(windowWasOpen: Bool) {
        lock.withLock {
            scopes = max(0, scopes - 1)
            if windowWasOpen { windows = max(0, windows - 1) }
            applyLevel()
        }
    }

    /// Under `lock`. `VERBOSE` while any window is open, `WARNING` otherwise: set
    /// every time and not only when the count changes, so that a level someone
    /// else moved meanwhile is put back where the windows say it belongs.
    private func applyLevel() {
        levels.set(windows > 0 ? LibavLogPolicy.windowLevel : LibavLogPolicy.alwaysLevel)
    }

    // MARK: - The consumer

    /// Take everything the ring holds, oldest first, into `lines` (cleared first).
    /// The array is the caller's so that nothing is allocated under the lock.
    func drain(into lines: inout [LibavLogLine]) {
        lines.removeAll(keepingCapacity: true)
        lock.withLock {
            for _ in 0..<min(stored, Self.ringCapacity) {
                if let line = slots[head] { lines.append(line) }
                slots[head] = nil
                head = (head + 1) % Self.ringCapacity
            }
            stored = 0
        }
    }

    // MARK: - The callback

    /// What libav's callback does with one message (see the type's documentation for
    /// the order). `internal` so that a test can feed a tap that is not the
    /// process's; the process's tap gets here from `libavTapCallback`.
    func handle(
        _ context: UnsafeMutableRawPointer?, _ rawLevel: Int32, _ format: UnsafePointer<CChar>?, _ arguments: CVaListPointer
    ) {
        // libav ORs a colour into the level's second byte (`AV_LOG_C`); `AV_LOG_QUIET`
        // and the other negative levels are not messages.
        let level = rawLevel < 0 ? rawLevel : (rawLevel & 0xFF)
        // 1. The level, before anything else. libav's own number is the threshold: a
        //    start's window raises it, the tap lowers it again.
        guard level >= 0, level <= levels.get() else { return }
        guard let format else { return }
        // 2. The context's name - only a line above a warning has to be on the list.
        let name = Self.contextName(context)
        if level > LibavLogPolicy.alwaysLevel {
            guard let name, LibavLogPolicy.classIsListed(name) else { return }
        }
        // 3. Is anyone listening?
        guard shouldFormat() else { return }
        // 4. + 5. Format, then make it safe.
        guard let line = Self.makeLine(context, level, name, format, arguments, onDropped: { [self] in noteDroppedByContent() })
        else { return }
        if let probe = reentrancyProbe { probe() }
        // 6. Keep it.
        keep(line)
    }

    /// Under no lock but this call's own: whether a line that passed the level and
    /// the class is to be formatted at all, and the count that says it was.
    private func shouldFormat() -> Bool {
        lock.withLock {
            guard scopes > 0 else { return false }
            storedCounters.formatted += 1
            return true
        }
    }

    private func noteDroppedByContent() {
        lock.withLock { storedCounters.droppedByContent += 1 }
    }

    private func keep(_ line: LibavLogLine) {
        let observer: (@Sendable (LibavLogLine, UInt32) -> Void)? = lock.withLock {
            guard stored < Self.ringCapacity else {
                storedCounters.droppedFull += 1
                return nil
            }
            slots[(head + stored) % Self.ringCapacity] = line
            stored += 1
            storedCounters.kept += 1
            return storedObserver
        }
        observer?(line, pthread_mach_thread_np(pthread_self()))
    }

    /// The context's own name (`h264` for a decoder's context, `mpegts` for the
    /// demuxer's), the way libav's own formatter reads it: the first field of any
    /// context is a pointer to its `AVClass`. `nil` for a message with no context.
    private static func contextName(_ context: UnsafeMutableRawPointer?) -> UnsafePointer<CChar>? {
        guard let context else { return nil }
        guard let classPointer = context.assumingMemoryBound(to: UnsafePointer<AVClass>?.self).pointee else { return nil }
        if let itemName = classPointer.pointee.item_name { return itemName(context) }
        return classPointer.pointee.class_name
    }

    /// The formatter, the clean-up and the filter: a line, or `nil` for one that is
    /// empty, unformattable, or not safe (`onDropped` is told of the last).
    private static func makeLine(
        _ context: UnsafeMutableRawPointer?, _ level: Int32, _ name: UnsafePointer<CChar>?,
        _ format: UnsafePointer<CChar>, _ arguments: CVaListPointer, onDropped: () -> Void
    ) -> LibavLogLine? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: lineCapacity) { buffer -> LibavLogLine? in
            guard let base = buffer.baseAddress else { return nil }
            // `print_prefix` is read as "print the `[name @ 0x...]` prefix": not wanted, it
            // holds a pointer. libav puts it only when this is non-zero.
            var printPrefix: Int32 = 0
            guard av_log_format_line2(context, level, format, arguments, base, Int32(buffer.count), &printPrefix) >= 0
            else { return nil }
            base[buffer.count - 1] = 0
            let bytes = UnsafeMutableRawPointer(base).assumingMemoryBound(to: UInt8.self)
            let prefix = Self.prefix(for: name)
            let room = max(8, maxTextBytes - prefix.count)
            let length = LibavLogPolicy.sanitize(bytes, length: Int(strlen(base)), limit: room)
            guard length > 0 else { return nil }
            guard LibavLogPolicy.isSafe(UnsafeBufferPointer(start: bytes, count: length)) else {
                onDropped()
                return nil
            }
            var text = prefix
            text.append(contentsOf: UnsafeBufferPointer(start: bytes, count: length))
            return LibavLogLine(level: level, text: String(decoding: text, as: UTF8.self))
        }
    }

    /// `[h264] ` for a context called `h264`: the name, cut to what a class name is
    /// (letters, digits, `_`, `-`, `.`), and no pointer behind it.
    private static func prefix(for name: UnsafePointer<CChar>?) -> [UInt8] {
        guard let name else { return [] }
        var prefix: [UInt8] = [0x5B]
        var index = 0
        while index < 24, name[index] != 0 {
            let byte = UInt8(bitPattern: name[index])
            let isNameByte = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A) || byte == 0x5F || byte == 0x2D || byte == 0x2E
            prefix.append(isNameByte ? byte : 0x3F)
            index += 1
        }
        guard index > 0 else { return [] }
        prefix.append(contentsOf: [0x5D, 0x20])
        return prefix
    }
}

/// The function libav's `av_log_set_callback` takes. A free function, so that it is
/// a plain C function pointer with no context to capture or to initialise lazily;
/// it finds the tap through `LibavLogTap.processWideTap`.
private func libavTapCallback(
    _ context: UnsafeMutableRawPointer?, _ level: Int32, _ format: UnsafePointer<CChar>?, _ arguments: CVaListPointer?
) {
    // libav's header says `va_list`; Swift imports it as an optional in a function pointer.
    guard let arguments else { return }
    LibavLogTap.processWideTap?.takeUnretainedValue().handle(context, level, format, arguments)
}
