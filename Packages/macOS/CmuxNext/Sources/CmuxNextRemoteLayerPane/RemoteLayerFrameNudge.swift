import AppKit
import CmuxNextWakeups
import CmuxRemoteLayerWire
import QuartzCore

/// Puts each frame a helper commits on screen (PROTOCOL.md, "Showing each frame"). The window server shows a helper's
/// commit through the pane's `CALayerHost` only when cmux's window commits too; a helper's view that changed while
/// nothing in cmux did (a slider dragged in the pane) stood still on screen for seconds (2026-12-11). On each `frame`
/// the helper sends after a commit, this steps the hosted layer's opacity by a step no display shows, so cmux's window
/// commits a change over the picture: at once for the first `frame` since the last display refresh, and once more at
/// the next refresh, for a helper commit the window server took after cmux's. At most two of cmux's commits a refresh,
/// however many `frame`s come (stepping once per run-loop turn made up to 300 commits a second, 2026-12-11).
///
/// In a live resize of the window a `frame` steps nothing at once: cmux's window commits at each resize step anyway
/// (about two a refresh), and that commit shows every helper commit before it. Each pane's step at once was one more
/// commit of the window a refresh, eight with eight panes, which cost the drag 6 points of missed frames (19% against
/// 16% with no `frame`s, fences off, 2026-12-13 on cmux21). The step waits for the next refresh, and none is made when
/// a resize step's commit came after the `frame`.
///
/// A pane nobody sees steps nothing: its tab is not selected (the pane is parked hidden), it left the window, or the
/// window is minimized or covered. A helper animating in a hidden tab (a repeating SF Symbol pulse, 58 `frame`s a
/// second) made cmux's window commit twice a refresh for it, 25,168 steps in 5 minutes, alongside the tab switch
/// back to it (2026-12-21). Showing the pane again commits cmux's window, and that commit shows the helper's newest
/// picture, so nothing is owed then.
@MainActor
final class RemoteLayerFrameNudge {
    /// The opacities the hosted layer cycles through. 2/10,000 is under half of one step of a 10-bit display, so all
    /// three show the same pixels. Three, so a step never returns to the value cmux's last commit sent.
    static let opacities: [Float] = [1, 0.9999, 0.9998]

    private weak var layer: CALayer?
    private var index = 0
    /// A `frame` stepped since the last display refresh: more `frame`s before the next one wait for its step.
    private(set) var steppedSinceRefresh = false
    /// A `frame` came since the last refresh: the next one steps again.
    private(set) var trailingDue = false
    /// `frame`s received, opacity steps made, and `frame`s that waited for the refresh in a live resize
    /// (`remoteLayer.state`).
    private(set) var framesSeen = 0
    private(set) var steps = 0
    private(set) var waits = 0
    /// `frame`s that came while the pane was not shown (``isShown``) and stepped nothing.
    private(set) var unseen = 0
    /// In a live resize a `frame` waits for the refresh; false steps at once, as outside one (`debug.remote_layer`
    /// compares the two).
    var waitsInLiveResize = true
    /// The pane's view: the trailing step ticks on its window's refreshes.
    private weak var view: NSView?
    /// The window is in a live resize, read at each `frame`.
    private let inLiveResize: @MainActor () -> Bool
    /// The pane is on screen, read at each `frame` and refresh.
    private let isShown: @MainActor () -> Bool
    /// The pane's latency trace (``RemoteLayerLatencyTrace``), read at each mark.
    private let trace: @MainActor () -> RemoteLayerLatencyTrace
    private lazy var frames = FrameClient(owner: "remoteLayer.frame", isAnimation: false, scheduler: { [weak self] in
        self?.view.map(FrameScheduler.forView) ?? .app
    }) { [weak self] _ in self?.refreshed() ?? false }

    /// `inLiveResize`: the view's window is in a live resize (``NSView/inLiveResize``, the default). `isShown`: the
    /// pane is on screen (``isShown(_:)``, the default). `trace`: the pane's latency trace.
    init(view: NSView, inLiveResize: (@MainActor () -> Bool)? = nil, isShown: (@MainActor () -> Bool)? = nil,
         trace: @escaping @MainActor () -> RemoteLayerLatencyTrace = { RemoteLayerLatencyTrace(pane: 0) }) {
        self.view = view
        self.inLiveResize = inLiveResize ?? { [weak view] in view?.inLiveResize ?? false }
        self.isShown = isShown ?? { [weak view] in view.map(Self.isShown) ?? false }
        self.trace = trace
    }

    /// `view` is in a window, neither it nor a view around it is hidden, and its helper was told it shows
    /// (``RemoteLayerPaneSession/reportVisibility(focused:)``): one answer for both, so a helper that draws is also put on
    /// screen, and no `frame` asks the window server.
    static func isShown(_ view: NSView) -> Bool {
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return false }
        return (view as? RemoteLayerPaneView)?.session?.surfaceHidden != true
    }

    /// The layer showing the helper's context (nil: none). A new one starts opaque, with nothing due.
    func host(_ layer: CALayer?) {
        self.layer = layer
        index = 0
        layer?.opacity = Self.opacities[0]
        trailingDue = false
        steppedSinceRefresh = false
        if layer == nil { frames.deactivate() }
    }

    /// The helper committed a frame (`frame`).
    func helperCommitted() {
        framesSeen += 1
        guard layer != nil else { return }
        guard isShown() else {
            unseen += 1
            return
        }
        trailingDue = true
        frames.activate()
        if waitingInLiveResize {
            waits += 1
            return
        }
        guard !steppedSinceRefresh else { return }
        steppedSinceRefresh = true
        step()
    }

    /// cmux's window commits at the end of this run-loop turn anyway (the pane's geometry changed). In a live resize
    /// that commit shows the helper's commits so far, so the refresh owes the `frame`s before it no step. The new
    /// geometry reaches the helper, and the commit it draws for it sends a `frame` of its own, so the last picture of
    /// a resize still gets its step.
    func windowCommits() {
        guard waitingInLiveResize else { return }
        trailingDue = false
    }

    private var waitingInLiveResize: Bool { waitsInLiveResize && inLiveResize() }

    /// A display refresh: the trailing step, if a `frame` came since the last refresh. True keeps the refreshes coming
    /// while `frame`s do (a drag sends one a refresh); the first refresh with none since lets the client idle, so an
    /// idle helper costs cmux nothing.
    func refreshed() -> Bool {
        trace().mark("cmux.refresh")
        steppedSinceRefresh = false
        guard trailingDue, layer != nil, isShown() else {
            trailingDue = false
            return false
        }
        trailingDue = false
        step()
        return true
    }

    private func step() {
        guard let layer else { return }
        index = (index + 1) % Self.opacities.count
        // The pane's view commits this in the run-loop turn's implicit transaction, with whatever else changed (an
        // explicit one here would only nest in it). The host layer's actions leave opacity out, so it never animates.
        layer.opacity = Self.opacities[index]
        steps += 1
        trace().mark("cmux.step")
    }
}
