import AppKit

extension TerminalFramePresenter {
    /// Whether a split, a close, a zoom or an unzoom moves `view`'s pane now (``TerminalHostView/ridesCommitMotion``):
    /// a frame of its new size only (`GHOSTTY_HOST_FRAME_READY`) waits, and the surface keeps its last whole picture,
    /// until the program drew a whole picture at its new grid (`GHOSTTY_HOST_FRAME_READY_PROGRAM`) or the motion ends.
    /// On every screen: a program on the primary screen can repaint too (an agent's TUI clears its rows, then draws them
    /// again), and the pane is moving, so a shell's reflow that waits to the end costs nothing a person sees as lag.
    static func ridesCommitMotion(_ view: TerminalSurfaceView) -> Bool {
        (view.superview as? TerminalHostView)?.ridesCommitMotion == true
    }
}
