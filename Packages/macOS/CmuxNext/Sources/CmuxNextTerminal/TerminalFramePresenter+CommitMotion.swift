import AppKit

extension TerminalFramePresenter {
    /// Whether a split, a close, a zoom or an unzoom moves `view`'s pane now (``TerminalHostView/ridesCommitMotion``).
    /// The view has its final size from the motion's first frame, and its grid goes to the program with that size
    /// (``TerminalSurfaceView/updateSurfaceSize(forceReport:justShown:drawingAhead:replacingAhead:)``), so the program
    /// repaints at the new grid while the pane moves.
    static func ridesCommitMotion(_ view: TerminalSurfaceView) -> Bool {
        (view.superview as? TerminalHostView)?.ridesCommitMotion == true
    }

    /// Whether a frame of `view`'s new size only (`GHOSTTY_HOST_FRAME_READY`) waits, and the surface keeps its last whole
    /// picture, until its program drew a whole picture at the new grid (`GHOSTTY_HOST_FRAME_READY_PROGRAM`) or the
    /// motion ends: the view rides its pane's move and shows a program-drawn screen (the alternate screen: vim, htop,
    /// less, tmux, a full-screen agent). There a frame of the size only is the program's last picture clipped or padded,
    /// or the screen it cleared for its repaint. A primary-screen terminal shows Ghostty's reflow at once: that is the
    /// right picture in the first frame (T-KEYS 3), and a hold there only kept a shell's old lines narrow while its pane
    /// grew (cmux15, 2026-12-02: 217 ms of a zoom).
    static func holdsForCommitMotion(_ view: TerminalSurfaceView) -> Bool {
        ridesCommitMotion(view) && view.lane?.showsAlternateScreen == true
    }
}
