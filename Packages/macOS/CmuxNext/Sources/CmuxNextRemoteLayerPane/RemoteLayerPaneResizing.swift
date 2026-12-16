import CmuxRemoteLayerWire
import Darwin
import Dispatch

/// A fence made and not sent yet (``RemoteLayerPaneFences/make(from:)``): the window's next commit waits on it from the
/// moment it is made. One that is never sent is released when the last reference to it goes, which lets that commit go,
/// so no path can leave the window held for a fence the helper never got.
nonisolated final class RemoteLayerMadeFence {
    private var port: mach_port_t
    /// The window context it was made from.
    let source: any RemoteLayerFenceSource

    init(port: mach_port_t, source: any RemoteLayerFenceSource) {
        self.port = port
        self.source = source
    }

    /// The fence's send right, once: the caller owns it from here. 0 when it was taken already.
    func take() -> mach_port_t {
        defer { port = 0 }
        return port
    }

    deinit {
        if port != 0 { mach_port_deallocate(mach_task_self_, port) }
    }
}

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
    /// Commit fences, a measuring switch (`debug.remote_layer {op: "resize", commit_fence}` in DEV builds; off by
    /// default), with commit sends on (``RemoteLayerCommitSend``): a live resize's size goes to the helper from cmux's
    /// commit, and a fence made at the commit's first step (inside the transaction it holds, where Core Animation still
    /// makes one: in the commit itself it makes none) goes with it. The window server then shows that commit of cmux's
    /// only with each helper's picture of the same size, or at the helper's deadline: one fence and one draw per cmux
    /// frame, instead of one per resize step (``fencesInLiveResize``).
    var fencesCommits = false
    /// With commit fences: a commit within the time to composite of its vsync goes without its fence, so no hold can make
    /// it miss that vsync (the picture then shows a frame after the pane's size).
    var commitFencesSkipLate = false
    /// Commit fences made, sent, and let go unsent because the commit was late (`remoteLayer.state`).
    private(set) var commitFencesMade = 0
    private(set) var commitFencesSent = 0
    private(set) var commitFencesLate = 0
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
    func started() -> @Sendable (RemoteLayerMessage) -> Void {
        end()
        answers = RemoteLayerFenceAnswers()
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
    /// `made`: the commit fence made at the commit's first step (``makeCommitFence(from:)``), which this size carries
    /// instead of a new one.
    func fence(from source: @autoclosure () -> (any RemoteLayerFenceSource)?, deadline: UInt64, liveResize: Bool = false,
               made: RemoteLayerMadeFence? = nil) -> UInt64? {
        guard let fences else { return nil }
        if let made {
            let fence = fences.send(made, deadline: budgeted(deadline))
            if fence != nil { commitFencesSent += 1 }
            return fence
        }
        guard sendsFences(liveResize: liveResize) else {
            if inStep { liveResizeSizes += 1 }
            return nil
        }
        guard let source = source() else { return nil }
        return fences.fence(from: source, deadline: budgeted(deadline))
    }

    /// With commit fences on: the fence for the commit a live resize's first step of it opens, made from `source` (the
    /// pane's window context) now, inside that commit's transaction, and sent with the commit's newest size
    /// (``fence(from:deadline:liveResize:made:)``). Nil when off, or when the helper takes no fence now.
    func makeCommitFence(from source: @autoclosure () -> (any RemoteLayerFenceSource)?) -> RemoteLayerMadeFence? {
        guard inStep, fencesCommits, let fences, let source = source() else { return nil }
        let made = fences.make(from: source)
        if made != nil { commitFencesMade += 1 }
        return made
    }

    /// With ``commitFencesSkipLate``: whether a commit fence sent at `now` with `deadline` would hold cmux's commit past
    /// the vsync it can still make (``RemoteLayerPaneFences/holdsPastNextVsync(deadline:now:period:)``): it goes unsent.
    func skipsLateCommitFence(deadline: UInt64, now: UInt64, period: Double) -> Bool {
        guard commitFencesSkipLate, RemoteLayerPaneFences.holdsPastNextVsync(deadline: deadline, now: now, period: period) else { return false }
        commitFencesLate += 1
        return true
    }

    private func budgeted(_ deadline: UInt64) -> UInt64 {
        guard let budget else { return deadline }
        let (seconds, attoseconds) = budget.components
        return DispatchTime.now().uptimeNanoseconds + UInt64(max(seconds, 0)) * 1_000_000_000 + UInt64(max(attoseconds, 0) / 1_000_000_000)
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
                "commit_fence": fencesCommits, "commit_fence_skip_late": commitFencesSkipLate, "commit_fences_made": commitFencesMade,
                "commit_fences_sent": commitFencesSent, "commit_fences_late": commitFencesLate,
                // 0: the screen's next vsync.
                "fence_budget_ms": budget.map { Double($0.components.seconds) * 1000 + Double($0.components.attoseconds) / 1e15 } ?? 0,
                "helper_lag_ms": ["p50": percentile(0.5), "p95": percentile(0.95), "max": percentile(1), "count": lag.count]]
    }
}
