import Foundation

/// How much decoded picture a live pipeline holds, readable from any thread.
///
/// The feed loop owns the queue of decoded pictures and nothing else may look
/// into it: it lives on the feed queue, which for a live source is mostly parked
/// inside a blocking read, so a host that asked the queue (`feedQueue.sync`) would
/// wait for the network. So the feed loop *publishes* the two numbers here each
/// time they change, under a lock of this object's own, and the host reads them
/// from here. It is a pair of integers, not a reference to anything the pipeline
/// tears down (`routeDescription` once read the decoders, which `stop()` sets to
/// `nil` on another thread; this cannot do that), and it is never touched under
/// the pipeline's `stateLock`, so a callback may read it.
///
/// One per live pipeline; a film has none. A film's feed loop already runs its
/// pump without an extra lock and keeps doing so: the memory guard that reads
/// these is a live player's.
final class HeldPictureGauge: @unchecked Sendable {

    private let lock = NSLock()
    private var pending = 0
    private var poolFloor = 0
    private var acquisitionCount = 0

    /// - Parameters:
    ///   - pendingBytes: the decoded pictures waiting in the feed loop's queue
    ///     for the display layer.
    ///   - poolFloorBytes: what the CPU route's pixel pool keeps allocated
    ///     whether or not a picture is in it (`PixelBufferTransfer.minimumBufferCount`
    ///     buffers); 0 on the VideoToolbox route, whose buffers are the decoder's.
    func publish(pendingBytes: Int, poolFloorBytes: Int) {
        lock.withLock {
            acquisitionCount += 1
            pending = pendingBytes
            poolFloor = poolFloorBytes
        }
    }

    var pendingBytes: Int { lock.withLock { pending } }

    /// The larger of the pending pictures and the pool's floor: the pool's
    /// buffers are the pictures' (a pending picture is one of them), so the two
    /// overlap and a sum would count some twice. What it leaves out: the pictures
    /// the renderers hold, and pool buffers beyond the floor that nothing
    /// references — the pipeline does not know them.
    var footprintBytes: Int { lock.withLock { max(pending, poolFloor) } }

    /// For tests: how often the feed loop published.
    var acquisitions: Int { lock.withLock { acquisitionCount } }
}
