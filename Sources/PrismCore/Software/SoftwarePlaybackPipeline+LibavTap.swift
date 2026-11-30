import Foundation

/// The pipeline's three entry points to its tap. A film never calls the first, and
/// so has no scope, and the other two find none and return.
extension SoftwarePlaybackPipeline {

    /// **Live only** - a live `load` begins: libav's level is raised for the start's
    /// first ten seconds and the tap starts keeping what libav says. `now` is the
    /// pipeline's monotonic clock (`Timing.now`), which the ten seconds are counted
    /// on. A scope that a test put in `libavScope` beforehand (with a tap of its own)
    /// is the one that begins.
    func beginLibavScope(now: @escaping @Sendable () -> UInt64) {
        let scope = libavScope ?? LibavPipelineScope()
        libavScope = scope
        scope.begin(now: now)
    }

    /// The feed loop is at a packet: close the window when its ten seconds are over,
    /// and tell the host what libav said since the last time, as
    /// `LiveEvent.libavMessage` (at most a dozen per pipeline). On the feed queue,
    /// outside every lock of the pipeline, and **never from inside libav's
    /// callback**: the lines were put in a ring by the callback, on whichever thread
    /// libav logged on, and are taken out here. A film has no scope: a nil check.
    func forwardLibavLines() {
        guard let scope = libavScope else { return }
        deliverLibavEvents(scope.forward())
    }

    /// The pipeline is torn down, or has failed: the last lines are told (the ones
    /// that explain a failure are the ones that came last), libav's level goes back
    /// to `WARNING` (unless another live start is still in its first ten seconds),
    /// and the tap stops keeping lines for this pipeline. Idempotent.
    func endLibavScope() {
        guard let scope = libavScope else { return }
        deliverLibavEvents(scope.end())
    }

    private func deliverLibavEvents(_ events: [LiveEvent]) {
        guard !events.isEmpty, let handler = onLiveEvent else { return }
        for event in events { handler(event) }
    }
}
