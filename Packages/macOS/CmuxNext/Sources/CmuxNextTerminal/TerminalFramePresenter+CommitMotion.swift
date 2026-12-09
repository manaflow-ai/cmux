import AppKit
import GhosttyNextKit

extension TerminalFramePresenter {
    /// Whether a split, a close, a zoom or an unzoom moves `view`'s pane now (``TerminalHostView/ridesCommitMotion``).
    /// The view has its final size from the motion's first frame, and its grid goes to the program with that size
    /// (``TerminalSurfaceView/updateSurfaceSize(forceReport:justShown:drawingAhead:replacingAhead:)``), so the program
    /// repaints at the new grid while the pane moves.
    ///
    /// Nothing waits for that repaint (Aziz, 2026-12-07: "it should be atomic for terminal without making us lose
    /// frames, and in full screen mode where we don't control the way the terminal responds ... we let them size
    /// themselves, since waiting depends on the program"), but for a zoom's one bounded keep
    /// (``keepsForRepaint(_:of:age:)``). A frame of the new size shows with its bounds as soon as
    /// Ghostty drew it, in the commit that changes the pane (``TerminalHostView/commitWillResize(by:ready:)``):
    /// - The primary screen (a shell, scrollback, a program's scrolling output): that frame is Ghostty's own reflow at
    ///   the final grid, the picture the terminal rests at.
    /// - A program that draws its own screen (the alternate screen: vim, htop, a full-screen TUI; or one that erases and
    ///   repaints the primary screen at a new grid, as an inline agent TUI does): that frame is what the program had
    ///   drawn, clipped or padded to the new size, and each thing the program draws after it shows as it comes. No
    ///   output is paused for it, and no frame is held but by that keep.
    ///
    /// cmux#72678 had held every riding terminal's frame of its new size to the program's whole picture, the motion's
    /// end or 36 refreshes. That kept a shell's old picture at its old size in a pane that had already changed (4 to 6
    /// frames in a split or a close, the whole motion in a zoom), so it is gone for every terminal that was not seen
    /// to clear its own primary screen at a new grid, and for every split, close and unzoom.
    static func ridesCommitMotion(_ view: TerminalSurfaceView) -> Bool {
        (view.superview as? TerminalHostView)?.ridesCommitMotion == true
    }

    /// Refreshes from its request that a zoom keeps a terminal's last picture for its program's repaint, at most: the
    /// count cmux#72678 had (0.3 s at 120 Hz, 0.6 s at 60 Hz). The zoom's end ends the keep sooner.
    static let repaintKeepTicks: UInt64 = 36

    /// The one case where a drawn frame of a new size waits for the program (Aziz, 2026-12-01, a zoomed Claude Code:
    /// "the terminal disappears briefly towards the end of the full screen transition"): a zoom over a program that
    /// was seen to clear its primary screen in answer to the grid before this one (``TerminalSurfaceView/gridGoes(_:)``).
    /// Such a program erases its screen when it hears the zoom's grid and repaints it later, and without the keep the
    /// zoom shows the erased screen in between. With it the terminal keeps its last picture at its old size, on the top
    /// leading corner of its area where it stood in its pane (``TerminalSurfaceView/keepAtTopForRepaint()``), while the
    /// pane grows, and its new size shows with the program's whole picture at the new grid
    /// (`GHOSTTY_HOST_FRAME_READY_PROGRAM`), at the zoom's end, or after ``repaintKeepTicks`` refreshes, whichever is
    /// first. The program hears its grid at the zoom's begin either way, and no output is paused.
    ///
    /// Nothing else is kept: not a shell (it clears nothing at a new grid), not a full-screen program (the alternate
    /// screen), not a split, a close or an unzoom (an unzoom's last picture covers the terminal while its pane closes),
    /// and not the first size change over a program that was not seen clearing yet.
    static func keepsForRepaint(_ state: ghostty_host_frame_e, of view: TerminalSurfaceView, age: UInt64) -> Bool {
        guard view.frameOwnership.keepsForRepaint else { return false }
        let ownership = view.frameOwnership
        return keepsForRepaint(sizeOnly: state == GHOSTTY_HOST_FRAME_READY, programDrew: state == GHOSTTY_HOST_FRAME_READY_PROGRAM,
                               age: age, sizeIsWanted: ownership.inFlight != nil && ownership.inFlight == ownership.wanted?.size,
                               gridWaits: view.gridReports.isWaiting, alternateScreen: view.lane?.showsAlternateScreen == true)
    }

    /// The keep's rule for a terminal that a zoom armed it for.
    /// - Parameters:
    ///   - sizeOnly: Ghostty drew the frame of the new size before the program's whole picture at its grid (`READY`).
    ///   - programDrew: Ghostty drew it after the program's whole picture at the grid Ghostty has (`READY_PROGRAM`).
    ///   - age: Refreshes since the size was asked.
    ///   - sizeIsWanted: The size asked is still the size the pane wants (a newer size is never kept back).
    ///   - gridWaits: The grid has not gone to the program yet (its report waits for the refresh): a whole picture
    ///     drawn before it is not the program's answer to it.
    ///   - alternateScreen: A full-screen program draws the screen now.
    static func keepsForRepaint(sizeOnly: Bool, programDrew: Bool, age: UInt64, sizeIsWanted: Bool, gridWaits: Bool,
                                alternateScreen: Bool) -> Bool {
        guard age < repaintKeepTicks, sizeIsWanted, !alternateScreen else { return false }
        return sizeOnly || (programDrew && gridWaits)
    }
}
