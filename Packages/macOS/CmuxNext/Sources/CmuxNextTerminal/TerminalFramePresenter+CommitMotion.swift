import AppKit
import GhosttyNextKit

extension TerminalFramePresenter {
    /// Whether a split, a close, a zoom or an unzoom moves `view`'s pane now (``TerminalHostView/ridesCommitMotion``).
    /// The view has its final size from the motion's first frame, and its grid goes to the program with that size
    /// (``TerminalSurfaceView/updateSurfaceSize(forceReport:justShown:drawingAhead:replacingAhead:)``), so the program
    /// repaints at the new grid while the pane moves.
    ///
    /// While it rides, a frame of its new size only (`GHOSTTY_HOST_FRAME_READY`) waits and the surface keeps its last
    /// whole picture, until its program drew a whole picture at the current resize generation
    /// (`GHOSTTY_HOST_FRAME_READY_PROGRAM`), the motion ends, or ``commitMotionHoldTicks`` expires.
    static func ridesCommitMotion(_ view: TerminalSurfaceView) -> Bool {
        (view.superview as? TerminalHostView)?.ridesCommitMotion == true
    }

    /// Refreshes from its request a riding terminal holds at most (0.30 s at 120 Hz, aligned with commit-motion cap):
    /// prevents a stalled main-thread `finish()` from freezing a terminal for 0.75 s while still covering a full zoom.
    static let commitMotionHoldTicks: UInt64 = 36

    /// Stamps `generation` onto an already-pending request when it still targets `view`'s current wanted size and
    /// resize generation and has not already completed as a pre-motion `READY_PROGRAM` frame.
    func refreshCommitMotion(for view: TerminalSurfaceView, generation: UInt64) {
        let id = ObjectIdentifier(view)
        guard var request = requests[id],
              let inFlight = view.frameOwnership.inFlight,
              inFlight == view.frameOwnership.wanted?.size,
              request.generation == view.frameOwnership.resizeGeneration,
              view.hostFrame(present: false) != GHOSTTY_HOST_FRAME_READY_PROGRAM else { return }
        request.motionGeneration = generation
        requests[id] = request
    }

    /// Whether `view`'s ready frame in `state` waits during an active commit motion in refresh `epoch`.
    /// Superseded requests (`inFlight != wanted?.size`) are never held so the newer target size can be sent immediately.
    static func holdsForCommitMotion(
        _ request: Request, state: ghostty_host_frame_e, of view: TerminalSurfaceView, at epoch: UInt64
    ) -> Bool {
        guard state == GHOSTTY_HOST_FRAME_READY || state == GHOSTTY_HOST_FRAME_READY_PROGRAM else { return false }
        guard let host = view.superview as? TerminalHostView, host.ridesCommitMotion else { return false }
        guard let inFlight = view.frameOwnership.inFlight, inFlight == view.frameOwnership.wanted?.size else { return false }
        guard epoch &- request.epoch < commitMotionHoldTicks else { return false }
        if request.generation != view.frameOwnership.resizeGeneration { return true }
        if state == GHOSTTY_HOST_FRAME_READY { return true }
        return request.motionGeneration != host.commitMotionGeneration || view.gridReports.isWaiting
    }
}
