import Foundation
import Libavcodec
import Libavutil

/// The compressed picture packets a **live** pipeline has read from the demuxer
/// and not decoded yet: set aside, in order, so that the reader can go on to the
/// sound behind them.
///
/// **Why.** A channel's multiplex carries the sound 0.7 to 0.9 s behind the
/// picture of the same time, so a reader that wants the sound has to read 0.7 to
/// 0.9 s of picture first. The pipeline decodes every picture packet at once into
/// a queue that is capped in *bytes* (64 MiB), which is about 0.43 s of 1080i at 50
/// pictures a second: the reader stood at the cap, the sound it was waiting for
/// stayed in the stream, and the renderer ran dry. The same 0.9 s as compressed
/// packets are about 0.4 MB. So a picture packet that is read while the decoded
/// queue is full is **not decoded but kept here**, and the reader goes on reading
/// for as long as the sound wants more and this queue has room.
///
/// **What it does and does not do** (the rules the pipeline's pump keeps; the pump
/// is the only caller):
/// - **Order is strict.** Packets leave in the order they came in, and the pump
///   decodes everything set aside *before any picture packet it reads later*: a
///   new picture packet that arrives while this queue holds one is put behind it,
///   never past it.
/// - **A packet is never dropped for want of room.** The bound (`Settings`) is
///   what the pump asks (`hasRoom`) *before* it reads; a packet it has read is
///   always taken, so the queue can hold one packet more than the bound says.
///   When it has no room the reader stops, as it always did at the picture cap.
/// - **Freed when the position is lost.** A seek, a renderer's flush, a track
///   switch that rewinds the demuxer, the teardown and an error each end with
///   `releaseAll()`; nothing set aside outlives the decoder state it belonged to.
/// - **The film path never has one.** Only a live pipeline asks it anything; a
///   film's pump neither reads nor writes it.
///
/// A packet is kept as a **clone** (`av_packet_clone`): a new `AVPacket` that
/// references the demuxer packet's buffer, so no payload is copied for a packet
/// whose buffer is reference-counted (an MPEG-TS packet's is), and the demuxer
/// may unreference its own at once. Feed-queue state like everything the pump
/// touches: no lock, not readable from another thread.
struct DeferredVideoQueue {

    /// How much may wait here, and how a packet is copied and freed — the second
    /// is a seam so that a test can count copies and frees against each other.
    struct Settings {
        /// Bytes of compressed picture the queue may hold before the reader stops
        /// (`hasRoom` is false from here on). 6 MiB: 0.4 MB are 0.9 s of a 4 Mbit/s
        /// channel, and 6 MiB are over 10 s of it and about 3 s of a 15 Mbit/s one —
        /// far more than the sound's lag, and a rounding error against the 64 MiB the
        /// decoded pictures are allowed. `0` (or less) switches the queue off.
        var maxBytes = 6 << 20
        /// Seconds of picture the queue may span (the stream time between its oldest
        /// and its newest packet) before the reader stops. 4 s. `0` (or less)
        /// switches the queue off.
        var maxSpanSeconds = 4.0
        /// A new `AVPacket` referencing the same data, or `nil` when there is no memory.
        var clone: (UnsafePointer<AVPacket>) -> UnsafeMutablePointer<AVPacket>? = { av_packet_clone($0) }
        /// Give a packet made by `clone` back.
        var free: (UnsafeMutablePointer<AVPacket>) -> Void = { packet in
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&owned)
        }

        init() {}

        /// The queue is off: nothing is set aside, the pump behaves as it did without it.
        static var off: Settings {
            var settings = Settings()
            settings.maxBytes = 0
            settings.maxSpanSeconds = 0
            return settings
        }

        var isOn: Bool { maxBytes > 0 && maxSpanSeconds > 0 }
    }

    private struct Entry {
        let packet: UnsafeMutablePointer<AVPacket>
        let bytes: Int
        /// Stream time in seconds (the decode timestamp, else the presentation
        /// timestamp), `nil` when the packet carries neither.
        let seconds: Double?
    }

    /// Told after every change of the queue what it holds now (`bytes`, `spanSeconds`) and
    /// whether the change was a packet put at its back (`packetAdded`) or packets leaving it
    /// (decoded, or freed by `releaseAll()`). It is how a live pipeline counts the pictures
    /// set aside (`LiveCounterGauge.queueObserver`); the queue's behaviour does not depend on it.
    typealias Observer = (_ bytes: Int, _ spanSeconds: Double, _ packetAdded: Bool) -> Void

    private let settings: Settings
    private let observer: Observer?
    private var entries: [Entry] = []

    /// Bytes of compressed picture held.
    private(set) var bytes = 0

    init(_ settings: Settings = Settings(), observer: Observer? = nil) {
        self.settings = settings
        self.observer = observer
    }

    /// Whether the queue is switched on at all (`Settings.isOn`).
    var isOn: Bool { settings.isOn }
    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    /// The stream time between the oldest and the newest packet that has a
    /// timestamp, in seconds; `0` with fewer than two such packets. Never negative.
    var spanSeconds: Double {
        guard let oldest = entries.lazy.compactMap(\.seconds).first,
              let newest = entries.reversed().lazy.compactMap(\.seconds).first
        else { return 0 }
        return max(0, newest - oldest)
    }

    /// Whether the reader may read one more picture packet on this queue's
    /// account: the queue is on and **neither** bound has been reached. Asked
    /// before a read; a packet that was read is taken whatever this said.
    var hasRoom: Bool {
        settings.isOn && bytes < settings.maxBytes && spanSeconds < settings.maxSpanSeconds
    }

    /// The stream time of a packet in seconds, `nil` when it has no timestamp.
    static func seconds(of packet: UnsafePointer<AVPacket>, timeBase: AVRational) -> Double? {
        let dts = packet.pointee.dts
        let ticks = dts != swift_AV_NOPTS_VALUE() ? dts : packet.pointee.pts
        guard ticks != swift_AV_NOPTS_VALUE(), timeBase.den != 0 else { return nil }
        return Double(ticks) * av_q2d(timeBase)
    }

    /// Put a copy of `packet` at the back. The caller keeps its own packet (and
    /// unreferences it as it always does).
    /// - Throws: only when no copy can be made (out of memory): the packet is
    ///   neither kept nor dropped silently, the stream fails, as any read does.
    mutating func append(_ packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational) throws {
        guard let copy = settings.clone(UnsafePointer(packet)) else {
            throw FFmpegError(code: swift_AVERROR(ENOMEM), operation: "av_packet_clone")
        }
        let size = Int(max(0, packet.pointee.size))
        entries.append(Entry(packet: copy, bytes: size, seconds: Self.seconds(of: UnsafePointer(copy), timeBase: timeBase)))
        bytes += size
        observer?(bytes, spanSeconds, true)
    }

    /// The oldest packet, out of the queue. **The caller frees it** (`free(_:)`),
    /// whatever it then does with it.
    mutating func popFirst() -> UnsafeMutablePointer<AVPacket>? {
        guard !entries.isEmpty else { return nil }
        let entry = entries.removeFirst()
        bytes -= entry.bytes
        observer?(bytes, spanSeconds, false)
        return entry.packet
    }

    /// Give a packet taken with `popFirst()` back.
    func free(_ packet: UnsafeMutablePointer<AVPacket>) {
        settings.free(packet)
    }

    /// Free everything held: the position the packets belonged to is gone.
    /// - Returns: how many packets were freed.
    @discardableResult
    mutating func releaseAll() -> Int {
        let released = entries.count
        for entry in entries { settings.free(entry.packet) }
        entries.removeAll()
        bytes = 0
        if released > 0 { observer?(0, 0, false) }
        return released
    }
}
