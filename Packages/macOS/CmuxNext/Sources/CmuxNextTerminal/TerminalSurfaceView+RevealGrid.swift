import CmuxNextTerminalGeometry

extension TerminalSurfaceView {
    /// Sends `report`, the grid ``updateSurfaceSize(forceReport:justShown:drawingAhead:replacingAhead:revealResized:)``
    /// asked for: a forced one now; a key spring's or a drag's (`live`) through the coalescer's refresh; a reveal's grid
    /// of its predicted size (`justShown`, `revealed`) waits for the reveal's layout; any other grid at rest now, in
    /// place of a reveal's grid that waits.
    ///
    /// The reveal's grid: `prepareForReveal` sized the surface to the frame its pane's geometry predicts, and the
    /// layout gives it its real frame later in the turn. Sent at once as a forced report, a prediction the layout
    /// corrected reached the program as a bounce: 54x208, 53x205, 54x208 in 5-60 ms (feedback reveal-resize-bounce),
    /// and a program that reads its size after a debounce (an attached Claude Code session) saw no change, did not
    /// repaint, and kept the rows the smaller size moved. Now the layout's grid replaces it
    /// (``TerminalGridReporter/atRest(_:)``: nothing when the PTY has it) and the host's layout sends a prediction no
    /// layout corrected (``revealLayoutEnded()``), so a real size change still reaches the program in the same pass.
    func sendGrid(_ report: TerminalGridSize, force: Bool, live: Bool, justShown: Bool, revealed: Bool, replacingAhead: Bool) {
        if force {
            gridReports.now(report)
        } else if !live, justShown, revealed {
            gridReports.revealed(report)
            superview?.needsLayout = true // the host's layout ends the wait
        } else if !live {
            gridReports.atRest(report)
        } else {
            gridReports.coalesced(report, waitsForRefresh: justShown, replacesUnshown: replacingAhead)
        }
    }

    /// The host laid out (``TerminalHostView`` `layout()`): a reveal's grid that no layout replaced was the right one,
    /// and goes now. A key spring's or a drag's just-shown grid keeps waiting for the refresh (RESIZE P0 8).
    func revealLayoutEnded() {
        guard gridReports.waitsForLayout, !followsKeyResize, !isFollowingResizeGesture,
              !TerminalFramePresenter.ridesCommitMotion(self) else { return }
        gridReports.flush()
    }
}
