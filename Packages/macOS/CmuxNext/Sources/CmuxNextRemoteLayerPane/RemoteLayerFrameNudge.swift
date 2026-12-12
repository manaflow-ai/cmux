import AppKit
import CmuxNextWakeups
import QuartzCore

/// Puts each frame a helper commits on screen (PROTOCOL.md, "Showing each frame"). The window server shows a helper's
/// commit through the pane's `CALayerHost` only when cmux's window commits too; a helper's view that changed while
/// nothing in cmux did (a slider dragged in the pane) stood still on screen for seconds (2026-12-11). On each `frame`
/// the helper sends after a commit, this steps the hosted layer's opacity by a step no display shows, so cmux's window
/// commits a change over the picture: at once for the first `frame` since the last display refresh, and once more at
/// the next refresh, for a helper commit the window server took after cmux's. At most two of cmux's commits a refresh,
/// however many `frame`s come (stepping once per run-loop turn made up to 300 commits a second, 2026-12-11).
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
    /// `frame`s received, and opacity steps made (`remoteLayer.state`).
    private(set) var framesSeen = 0
    private(set) var steps = 0
    /// The pane's view: the trailing step ticks on its window's refreshes.
    private weak var view: NSView?
    private lazy var frames = FrameClient(owner: "remoteLayer.frame", isAnimation: false, scheduler: { [weak self] in
        self?.view.map(FrameScheduler.forView) ?? .app
    }) { [weak self] _ in self?.refreshed() ?? false }

    init(view: NSView) {
        self.view = view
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
        trailingDue = true
        frames.activate()
        guard !steppedSinceRefresh else { return }
        steppedSinceRefresh = true
        step()
    }

    /// A display refresh: the trailing step, if a `frame` came since the last refresh. True keeps the refreshes coming
    /// while `frame`s do (a drag sends one a refresh); the first refresh with none since lets the client idle, so an
    /// idle helper costs cmux nothing.
    func refreshed() -> Bool {
        steppedSinceRefresh = false
        guard trailingDue, layer != nil else {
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
    }
}
