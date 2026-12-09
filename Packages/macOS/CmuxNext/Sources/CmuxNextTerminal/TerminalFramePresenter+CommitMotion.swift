import AppKit

extension TerminalFramePresenter {
    /// Whether a split, a close, a zoom or an unzoom moves `view`'s pane now (``TerminalHostView/ridesCommitMotion``).
    /// The view has its final size from the motion's first frame, and its grid goes to the program with that size
    /// (``TerminalSurfaceView/updateSurfaceSize(forceReport:justShown:drawingAhead:replacingAhead:)``), so the program
    /// repaints at the new grid while the pane moves.
    ///
    /// Nothing waits for that repaint (Aziz, 2026-12-07: "it should be atomic for terminal without making us lose
    /// frames, and in full screen mode where we don't control the way the terminal responds ... we let them size
    /// themselves, since waiting depends on the program"). A frame of the new size shows with its bounds as soon as
    /// Ghostty drew it, in the commit that changes the pane (``TerminalHostView/commitWillResize(by:ready:)``):
    /// - The primary screen (a shell, scrollback, a program's scrolling output): that frame is Ghostty's own reflow at
    ///   the final grid, the picture the terminal rests at.
    /// - A program that draws its own screen (the alternate screen: vim, htop, a full-screen TUI; or one that erases and
    ///   repaints the primary screen at a new grid, as an inline agent TUI does): that frame is what the program had
    ///   drawn, clipped or padded to the new size, and each thing the program draws after it shows as it comes. No
    ///   frame is held and no output is paused for it.
    ///
    /// cmux#72678 had held every riding terminal's frame of its new size to the program's whole picture, the motion's
    /// end or 36 refreshes. That kept a shell's old picture at its old size in a pane that had already changed (4 to 6
    /// frames in a split or a close, the whole motion in a zoom), so it is gone.
    static func ridesCommitMotion(_ view: TerminalSurfaceView) -> Bool {
        (view.superview as? TerminalHostView)?.ridesCommitMotion == true
    }
}
