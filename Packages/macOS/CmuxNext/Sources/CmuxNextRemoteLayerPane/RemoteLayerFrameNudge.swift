import AppKit
import CmuxNextWakeups
import QuartzCore

/// Puts each frame a helper commits on screen (PROTOCOL.md, "Showing each frame"). The window server shows a helper's
/// commit through the pane's `CALayerHost` only when cmux's window commits too; a helper's view that changed while
/// nothing in cmux did (a slider dragged in the pane) stood still on screen for seconds (2026-12-11). On each `frame`
/// the helper sends after a commit, this steps the hosted layer's opacity by a step no display shows, so cmux's window
/// commits a change over the picture; once per run-loop turn, however many `frame`s the turn read, and once more at
/// the next display refresh, for a helper commit the window server took after cmux's.
@MainActor
final class RemoteLayerFrameNudge {
    /// The opacities the hosted layer cycles through. 2/10,000 is under half of one step of a 10-bit display, so all
    /// three show the same pixels. Three, so a step never returns to the value cmux's last commit sent.
    static let opacities: [Float] = [1, 0.9999, 0.9998]

    private weak var layer: CALayer?
    private var index = 0
    /// A step went into this run-loop turn's commit: another `frame` in the same turn adds nothing.
    private(set) var steppedThisTurn = false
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
        if layer == nil { frames.deactivate() }
    }

    /// The helper committed a frame (`frame`).
    func helperCommitted() {
        framesSeen += 1
        guard layer != nil else { return }
        trailingDue = true
        frames.activate()
        stepOncePerTurn()
    }

    /// A display refresh: the trailing step, if a `frame` came since the last refresh. True keeps the refreshes coming
    /// while `frame`s do (a drag sends one a frame); the first refresh with none since lets the client idle, so an idle
    /// helper costs cmux nothing.
    func refreshed() -> Bool {
        // The display link is a run-loop source of its own: a step made before it went out with an earlier pass.
        steppedThisTurn = false
        guard trailingDue, layer != nil else {
            trailingDue = false
            return false
        }
        trailingDue = false
        stepOncePerTurn()
        return true
    }

    /// The run-loop turn ended (its commit went out): the next `frame` steps again.
    func turnEnded() {
        steppedThisTurn = false
    }

    private func stepOncePerTurn() {
        guard !steppedThisTurn, let layer else { return }
        steppedThisTurn = true
        index = (index + 1) % Self.opacities.count
        // The pane's view commits this in the turn's implicit transaction, with whatever else changed (an explicit one
        // here would only nest in it). The host layer's actions leave opacity out, so it never animates.
        layer.opacity = Self.opacities[index]
        steps += 1
        // Blocks performed on the run loop run after the source that read this `frame`, before the turn's commit.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            // main-proof: blocks performed on RunLoop.main run on the main thread
            MainActor.assumeIsolated { self?.turnEnded() }
        }
    }
}
