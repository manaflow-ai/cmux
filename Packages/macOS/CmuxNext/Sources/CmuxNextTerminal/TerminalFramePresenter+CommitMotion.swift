import AppKit

extension TerminalFramePresenter {
    /// Whether a split, a close, a zoom or an unzoom moves `view`'s pane now (``TerminalHostView/ridesCommitMotion``).
    /// The view has its final size from the motion's first frame, and its grid goes to the program with that size
    /// (``TerminalSurfaceView/updateSurfaceSize(forceReport:justShown:drawingAhead:replacingAhead:)``), so the program
    /// repaints at the new grid while the pane moves.
    ///
    /// While it rides a zoom or an unzoom, a frame of its new size only (`GHOSTTY_HOST_FRAME_READY`) waits and the
    /// surface keeps its last whole picture, until its program drew a whole picture at the new grid
    /// (`GHOSTTY_HOST_FRAME_READY_PROGRAM`) or the motion ends; then the newest frame shows. A frame of the size only can
    /// be the screen the program erased to repaint it at the new grid: a zoomed Claude Code (primary screen,
    /// `ESC [2J ESC [3J ESC [H` then its transcript) showed its pane empty near the zoom's end (Aziz, 2026-12-01: "should
    /// keep terminal alive until the very end of the transition"). Nothing tells that frame from a shell's reflow
    /// before the program answers, so a zoom's terminal waits, as an unzoom's terminal shows its last frame to its end
    /// (``PaneCommitMotionLastFrameGiving``). A split's or a close's terminal does not keep it to the end
    /// (``holdsForCommitMotion(_:requested:at:)``).
    static func ridesCommitMotion(_ view: TerminalSurfaceView) -> Bool {
        (view.superview as? TerminalHostView)?.ridesCommitMotion == true
    }

    /// Refreshes from its request a riding terminal's frame of its new size only waits at most: well past a zoom's
    /// motion (about a third of a second), so the motion's end shows it. A motion whose end never came (its frame ticks
    /// stopped) never keeps the terminal at its old size: a program that does not redraw never stops a resize.
    static let commitMotionHoldTicks: UInt64 = 90

    /// Whether `view`'s frame of its new size only, requested in refresh `requested`, waits in refresh `epoch`.
    ///
    /// Only a zoom's or an unzoom's terminal keeps its last whole picture to the program's answer or the motion's end:
    /// its one pane grows over (or closes onto) the others, and the erase of a full-screen program would show there.
    /// A split's or a close's terminal shows its reflow at once on the primary screen, and waits at most the resize's
    /// own bound on the alternate screen, as at a key's resize (motion design: "primary screen: the reflow frame at
    /// once; alternate screen: hold at most 3 refreshes"). A growing pane's new picture is then only uncovered by its
    /// clip; held to the end, a shell showed its old picture for the whole close, then its reflow in one frame.
    static func holdsForCommitMotion(_ view: TerminalSurfaceView, requested: UInt64, at epoch: UInt64) -> Bool {
        guard let host = view.superview as? TerminalHostView, host.ridesCommitMotion else { return false }
        let waited = epoch &- requested
        if host.commitMotionKeepsPicture { return waited < commitMotionHoldTicks }
        return view.lane?.showsAlternateScreen == true && waited < resizeHoldTicks
    }
}
