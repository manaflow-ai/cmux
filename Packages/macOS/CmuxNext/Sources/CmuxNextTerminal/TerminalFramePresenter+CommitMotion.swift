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

    /// A layout change that shows in one frame placed its panes in this step (a held snap's present:
    /// `PaneCommitSurface.commitDidShow()`). Each terminal whose frame of its new size is drawn shows it with its
    /// bounds now, in the step that placed its pane; every other request waits for the turn's pass, as before.
    ///
    /// Why not the turn's pass alone: in a film of a column's splits on a loaded Mac, read frame by frame (2026-12-08),
    /// two splits of seven showed the new layout one refresh before their terminals' pictures of the new sizes. The
    /// app's own record of those two counted no wait and no late frame: each terminal's frame was presented within
    /// the refresh that placed its pane, and the main thread was busy long in both. That fits a commit that went out
    /// between the placing step and the pass at the turn's end. What made it is not known (a commit from another
    /// thread and a flush on the main thread both fit; neither is proven), and no build had held this change when it
    /// was written. With the present in the placing step, the pane's new frame and the terminal's picture are set
    /// together and nothing runs between them.
    ///
    /// It is ``pass()`` with these differences. It shows only what is drawn: a request whose frame is not drawn, or
    /// whose group still waits, is left to the turn's pass and counted there. The sizes drawn ahead go after the
    /// turn's pass, as always. A frame that lands here is not in a commit yet, so Ghostty hears of its commit only
    /// after the turn's pass came (``pass()`` runs just before that commit): told at the next refresh, which can come
    /// in this same turn, it could present its next frame off the main thread ahead of the bounds set here.
    ///
    /// One pass for the surfaces of one change: a second call without a request since does nothing. O(requests).
    func passWithChange() {
        guard requestedSincePass, !passesWithChange else { return }
        passesWithChange = true
        defer { passesWithChange = false }
        pass()
    }

    /// A layout change placed the pane of `view` in this step, and `view` shows no frame yet (a split's new pane): its
    /// first frame, when Ghostty has drawn it, becomes its layer's contents now, so the pane comes in with its picture
    /// in one commit. It is what a refresh does for a watched terminal (`tick()`), in the step that places the pane
    /// instead of at the refresh after it: the bounds already have the frame's size (they were given without a
    /// present). The terminal is watched from here, as it is from its first size, so its commit is reported at the
    /// refreshes after it as for any first frame (`tick()`). Nothing for a frame that is not drawn, for one drawn
    /// ahead of its bounds, or for a terminal a request owns (the turn's pass shows it).
    func showFirstFrameWithChange(_ view: TerminalSurfaceView) {
        let ownership = view.frameOwnership
        guard ownership.embedderPresents, ownership.ahead == nil, view.presentedFrame == nil, !isWaiting(view) else { return }
        let state = view.hostFrame(present: false)
        guard state == GHOSTTY_HOST_FRAME_READY || state == GHOSTTY_HOST_FRAME_READY_PROGRAM else { return }
        CATransaction.lock()
        _ = view.hostFrame(present: true)
        CATransaction.unlock()
        watch(view)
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
