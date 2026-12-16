import CmuxRemoteLayerWire
import Darwin
import Dispatch

/// A pane's resizing in step, across its helper's runs: the running helper's fence answers, read by its channel, and
/// its fences once it names a fence service.
@MainActor
final class RemoteLayerPaneResizing {
    /// Off only for a comparison (`debug.remote_layer {op: "resize"}` in DEV builds): new sizes go without fences.
    var inStep = true
    /// A window live resize (the person dragging the window's edge) goes without fences unless this is on: with only the
    /// helper's deadline, fences cost the drag frames: eight sample panes missed 53-56% of the drag's refreshes on screen
    /// with them, 28-33% without, while every frame was in step (0% out of step against 39-46%), and cmux's own frames
    /// were as late either way (36-39% of display-link frames missed): not main-thread time, the window server showing
    /// a commit a fence held at a later vsync. Made and sent but let go before cmux's commit, they cost nothing
    /// (2026-12-15, cmux21 and cmux22, Debug build). On, cmux also lets each commit go itself at its vsync
    /// (``hostMargin``), which is to make them cost nothing; it stays off until that is measured
    /// (`debug.remote_layer {op: "resize", live_fences}` in DEV builds).
    var fencesInLiveResize = false
    /// New sizes sent without a fence because the window was in a live resize (`remoteLayer.state`).
    private(set) var liveResizeSizes = 0
    private var answers = RemoteLayerFenceAnswers()
    private var fences: RemoteLayerPaneFences?
    private let clock: any Clock<Duration>
    /// DEV comparisons (`debug.remote_layer resize {...}`): one fence per commit of the window for every pane in it
    /// (`shared_fence`: the panes' ``RemoteLayerSharedFences``), the deadline's margin before the vsync in seconds (`margin_ms`;
    /// nil: an eighth of a frame, at least 2 ms), and fences only for a helper that drew its newest sizes by their
    /// deadlines (`adaptive`), and the fence trace (`trace`, ``RemoteLayerPaneFences/trace``).
    var sharedFences: RemoteLayerSharedFences?
    var margin: Double?
    /// How long a fence may hold cmux's commit after it went (`hold_ms`, ``RemoteLayerPaneFences/hold``).
    var hold: Duration? {
        didSet { fences?.hold = hold }
    }
    /// In a live resize, a fence still out at the vsync cmux's commit makes, less this margin (seconds) for the window
    /// server to composite the frame, no longer holds it: cmux lets the commit go itself (off the main thread), so a fence
    /// never shows cmux's frame at a later vsync than it would have without one, whatever deadline the helper had (a
    /// resize step's commit can go frames after its size was sent: steps chain per commit); a commit within the margin
    /// of its vsync is let go at once. A helper that drew the size by then shows in step. Nil: only the helper's
    /// deadline (`debug.remote_layer resize {host_margin_ms: 0}`).
    var hostMargin: Double? = RemoteLayerPaneResizing.liveResizeHostMargin
    static let liveResizeHostMargin = 0.003
    /// Frames added to the helper's deadline (`extra_frames`): with `hostMargin` cmux lets its commit go itself, so a
    /// helper may try for longer without holding cmux's frame past its vsync.
    var extraFrames = 0
    var adaptive = false
    var tracing = false {
        didSet { fences?.tracing = tracing }
    }
    /// Whether the helper drew each of its newest sizes by the deadline it had, or would have had without a fence
    /// (newest last, at most ``RemoteLayerPaneResizing/outcomes``).
    private(set) var inTime: [Bool] = []
    static let outcomes = 8
    /// Sizes sent without a fence because the helper fell behind (`adaptive`), with the deadline each would have had.
    private var unfenced: [(width: Double, height: Double, deadline: UInt64)] = []
    /// Sizes `adaptive` sent without a fence.
    private(set) var adaptiveSkips = 0

    init(clock: any Clock<Duration>) {
        self.clock = clock
    }

    /// A new helper run: what its channel calls with each message, off the main thread, so a fence deadline sees an
    /// answer the main thread has not handled yet.
    func started() -> @Sendable (RemoteLayerMessage) -> Void {
        end()
        answers = RemoteLayerFenceAnswers()
        inTime = []
        unfenced = []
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
        fences?.tracing = tracing
        fences?.hold = hold
    }

    /// Instead of the screen's next vsync, a fixed time from sending for the helper to draw each size in step
    /// (`debug.remote_layer {op: "resize", budget_ms}` in DEV builds, to compare).
    var budget: Duration?

    /// Whether a new size goes with a fence, when the pane's window is in a live resize (`liveResize`) or not.
    func sendsFences(liveResize: Bool) -> Bool {
        inStep && (!liveResize || fencesInLiveResize)
    }

    /// The fence for a new pane size, made from `source` (the pane's window context), for the helper to draw by
    /// `deadline` (``RemoteLayerPaneFences/vsyncDeadline(now:last:period:)``); nil when it goes without one. In a live
    /// resize of the window (`liveResize`) cmux lets its commit go itself at its vsync (``hostMargin``).
    /// `size` is the new size (the `adaptive` comparison remembers the deadline of one it sends without a fence);
    /// `stamp` goes in the fence trace.
    func fence(from source: @autoclosure () -> (any RemoteLayerFenceSource)?, deadline: UInt64, liveResize: Bool = false,
               size: (width: Double, height: Double)? = nil, stamp: RemoteLayerFenceStamp = .init()) -> UInt64? {
        guard let fences else { return nil }
        guard sendsFences(liveResize: liveResize) else {
            if inStep { liveResizeSizes += 1 }
            return nil
        }
        var deadline = deadline
        if let budget {
            let (seconds, attoseconds) = budget.components
            deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(seconds, 0)) * 1_000_000_000 + UInt64(max(attoseconds, 0) / 1_000_000_000)
        }
        deadline += UInt64(max(extraFrames, 0)) * stamp.period
        if adaptive, !keepsUp {
            adaptiveSkips += 1
            if let size {
                unfenced.append((size.width, size.height, deadline))
                if unfenced.count > Self.outcomes { unfenced.removeFirst(unfenced.count - Self.outcomes) }
            }
            return nil
        }
        guard let source = source() else { return nil }
        return fences.fence(from: source, deadline: deadline, stamp: stamp, shared: sharedFences, hostMargin: liveResize ? hostMargin : nil)
    }

    /// The helper drew its two newest sizes by their deadlines, or has drawn none yet: `adaptive` fences its next size.
    var keepsUp: Bool { inTime.suffix(2).allSatisfy { $0 } }

    private func record(_ drewInTime: Bool) {
        inTime.append(drewInTime)
        if inTime.count > Self.outcomes { inTime.removeFirst(inTime.count - Self.outcomes) }
    }

    func resized(_ resized: RemoteLayerMessage.Resized) {
        fences?.resized(resized)
        if resized.fence != nil {
            // A commit that carried its fence came by the deadline.
            record(true)
        } else if let index = unfenced.lastIndex(where: { $0.width == resized.width && $0.height == resized.height }) {
            // A size sent without a fence: would its fence have made it?
            if let committed = resized.committed { record(committed <= unfenced[index].deadline) }
            unfenced.removeFirst(index + 1)
        }
    }

    /// The helper let fence `fence` go: it could not draw its size by the deadline.
    func released(_ fence: UInt64) {
        record(false)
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
                "helper_lag_ms": ["p50": percentile(0.5), "p95": percentile(0.95), "max": percentile(1), "count": lag.count],
                "shared_fence": sharedFences != nil, "fence_margin_ms": (margin ?? 0) * 1000, "adaptive": adaptive, "adaptive_skips": adaptiveSkips,
                "in_time": inTime, "fence_hold_ms": hold.map { Double($0.components.seconds) * 1000 + Double($0.components.attoseconds) / 1e15 } ?? 0,
                "host_invalidations": answers.invalidated, "fence_host_margin_ms": (hostMargin ?? 0) * 1000, "fence_extra_frames": extraFrames, "fence_create_count": fences?.made ?? 0,
                "fence_create_ns": Int(truncatingIfNeeded: fences?.makeNanos ?? 0), "fence_send_ns": Int(truncatingIfNeeded: fences?.sendNanos ?? 0),
                "fences_shared": sharedFences?.copies ?? 0, "fence_trace": tracing ? (fences?.traceRows ?? []) : []]
    }
}
