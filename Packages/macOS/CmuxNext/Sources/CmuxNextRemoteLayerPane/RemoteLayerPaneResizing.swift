import CmuxRemoteLayerWire
import Darwin
import Dispatch

/// A pane's resizing in step, across its helper's runs: the running helper's fence answers, read by its channel, and
/// its fences once it names a fence service.
@MainActor
final class RemoteLayerPaneResizing {
    /// Off only for a comparison (`debug.remote_layer {op: "resize"}` in DEV builds): new sizes go without fences.
    var inStep = true
    /// A window live resize (the person dragging the window's edge) goes without fences: each of the window's frames
    /// would wait for every helper pane's commit, the slowest of them: with eight panes (and no frame nudges) the drag
    /// missed 31% of its frames with fences, 16% without, 7% with the helpers stopped (2026-12-13, cmux21). A
    /// helper's picture then follows the pane's size by a frame, its top left in place, the canvas's background beyond
    /// it. True only for a comparison (`debug.remote_layer {op: "resize", live_fences}` in DEV builds).
    var fencesInLiveResize = false
    /// New sizes sent without a fence because the window was in a live resize (`remoteLayer.state`).
    private(set) var liveResizeSizes = 0
    private var answers = RemoteLayerFenceAnswers()
    private var fences: RemoteLayerPaneFences?
    private let clock: any Clock<Duration>

    init(clock: any Clock<Duration>) {
        self.clock = clock
    }

    /// A new helper run: what its channel calls with each message, off the main thread, so a fence deadline sees an
    /// answer the main thread has not handled yet.
    func started(answers: RemoteLayerFenceAnswers = RemoteLayerFenceAnswers()) -> @Sendable (RemoteLayerMessage) -> Void {
        end()
        self.answers = answers
        return answers.peek
    }

    /// The helper is up and named its fence inbox, or none. `peer` is the pid on the other end of its socket, as the
    /// kernel reports it: only an inbox named for that pid gets fences (``RemoteLayerFenceOutbox``), so a helper cannot
    /// have cmux send them to another process.
    func ready(fenceInbox: String?, peer: pid_t?) {
        fences?.end()
        fences = fenceInbox.flatMap { name in peer.flatMap { RemoteLayerFenceOutbox(service: name, peer: $0) } }.map {
            RemoteLayerPaneFences(sink: $0, answers: answers, clock: clock)
        }
    }

    /// Instead of the screen's next vsync, a fixed time from sending for the helper to draw each size in step
    /// (`debug.remote_layer {op: "resize", budget_ms}` in DEV builds, to compare).
    var budget: Duration?

    /// Whether a new size goes with a fence, when the pane's window is in a live resize (`liveResize`) or not.
    func sendsFences(liveResize: Bool) -> Bool {
        inStep && (!liveResize || fencesInLiveResize)
    }

    /// The fence for a new pane size, made from `source` (the pane's window context), for the helper to draw by
    /// `deadline` (``RemoteLayerPaneFences/vsyncDeadline(now:last:period:)``); nil when it goes without one, as in a
    /// live resize of the window (`liveResize`).
    func fence(from source: @autoclosure () -> (any RemoteLayerFenceSource)?, deadline: UInt64, liveResize: Bool = false) -> UInt64? {
        guard let fences else { return nil }
        guard sendsFences(liveResize: liveResize) else {
            if inStep { liveResizeSizes += 1 }
            return nil
        }
        guard let source = source() else { return nil }
        var deadline = deadline
        if let budget {
            let (seconds, attoseconds) = budget.components
            deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(seconds, 0)) * 1_000_000_000 + UInt64(max(attoseconds, 0) / 1_000_000_000)
        }
        return fences.fence(from: source, deadline: deadline)
    }

    func resized(_ resized: RemoteLayerMessage.Resized) {
        fences?.resized(resized)
    }

    /// The helper is gone, or its connection: nothing stays held for it.
    func end() {
        fences?.end()
        fences = nil
    }

    var report: [String: Any] {
        let lag = (fences?.helperLag ?? []).sorted()
        func percentile(_ p: Double) -> Double {
            lag.isEmpty ? 0 : Double(lag[min(lag.count - 1, Int(Double(lag.count) * p))]) / 1_000_000
        }
        return ["fences": fences != nil, "fences_sent": Int(truncatingIfNeeded: fences?.sent ?? 0),
                "fences_answered": Int(truncatingIfNeeded: answers.latest), "fences_carried": fences?.carried ?? 0,
                "fences_released": answers.released, "fence_missed": fences?.missed != nil, "resizes_in_step": inStep,
                "fences_in_live_resize": fencesInLiveResize, "live_resize_sizes": liveResizeSizes,
                // 0: the screen's next vsync.
                "fence_budget_ms": budget.map { Double($0.components.seconds) * 1000 + Double($0.components.attoseconds) / 1e15 } ?? 0,
                "helper_lag_ms": ["p50": percentile(0.5), "p95": percentile(0.95), "max": percentile(1), "count": lag.count]]
    }
}
