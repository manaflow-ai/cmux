import AppKit

extension TerminalFramePresenter {
    /// Whether a split, a close, a zoom or an unzoom moves `view`'s pane now (``TerminalHostView/ridesCommitMotion``).
    /// The view has its final size from the motion's first frame, and its grid goes to the program with that size
    /// (``TerminalSurfaceView/updateSurfaceSize(forceReport:justShown:drawingAhead:replacingAhead:)``), so the program
    /// repaints at the new grid while the pane moves.
    ///
    /// While it rides, a frame of its new size only (`GHOSTTY_HOST_FRAME_READY`) waits and the surface keeps its last
    /// whole picture, until its program drew a whole picture at the new grid (`GHOSTTY_HOST_FRAME_READY_PROGRAM`) or the
    /// motion ends; then the newest frame shows. A frame of the size only can be the screen the program erased to
    /// repaint it at the new grid: a zoomed Claude Code (primary screen, `ESC [2J ESC [3J ESC [H` then its transcript)
    /// showed its pane empty near the zoom's end (Aziz, 2026-12-01: "should keep terminal alive until the very end of
    /// the transition"). Nothing tells that frame from a shell's reflow before the program answers, and the program's
    /// erase can come after the size's frame showed, when nothing holds the frames after it, so every riding terminal
    /// waits: a shell's reflow shows at the motion's end, as an unzoom's terminal shows its last frame to its end
    /// (``PaneCommitMotionLastFrameGiving``).
    static func ridesCommitMotion(_ view: TerminalSurfaceView) -> Bool {
        (view.superview as? TerminalHostView)?.ridesCommitMotion == true
    }

    /// Refreshes from its request a riding terminal's frame of its new size only waits at most: well past a zoom's
    /// motion (about a third of a second), so the motion's end shows it. A motion whose end never came (its frame ticks
    /// stopped) never keeps the terminal at its old size: a program that does not redraw never stops a resize.
    static let commitMotionHoldTicks: UInt64 = 90

    /// Whether `view`'s frame of its new size only, requested in refresh `requested`, waits in refresh `epoch`.
    static func holdsForCommitMotion(_ view: TerminalSurfaceView, requested: UInt64, at epoch: UInt64) -> Bool {
        ridesCommitMotion(view) && epoch &- requested < commitMotionHoldTicks
    }
}
