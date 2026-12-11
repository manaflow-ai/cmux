import AppKit
import CmuxNextTerminalGeometry
import GhosttyNextKit

/// What a layout change asks of a terminal before it shows (``TerminalHostView/commitWillResize(by:ready:)``).
extension TerminalSurfaceView {
    /// Whether a layout change may wait for this terminal's frame at its new size: its window's commit owns its frame
    /// and it shows.
    var drawsForCommit: Bool { frameOwnership.embedderPresents && isShown && surface != nil }

    /// Whether the size drawn ahead for the next commit has its frame: Ghostty has the size and is past drawing it. A
    /// size that has not gone to Ghostty yet (it goes after its turn's pass) is not drawn; none at all is nothing to
    /// wait for.
    var aheadIsDrawn: Bool {
        #if DEBUG || CMUX_BENCH_HOOKS
        if let drawn = frameOwnership.aheadDrawnForTests { return drawn }
        #endif
        if frameOwnership.pendingAhead != nil { return false }
        guard frameOwnership.ahead != nil else { return true }
        return hostFrame(present: false) != GHOSTTY_HOST_FRAME_PENDING
    }

    /// Whether this terminal shows no frame yet and Ghostty has not drawn its first one: its layer has no contents, its
    /// window's commit owns its frame, and Ghostty has nothing drawn to present (none, or one it is drawing). A hidden
    /// terminal draws none and waits for none. One ask of Ghostty, no present.
    var awaitsFirstFrame: Bool {
        guard frameOwnership.embedderPresents, presentedFrame == nil else { return false }
        let state = hostFrame(present: false)
        return state == GHOSTTY_HOST_FRAME_NONE || state == GHOSTTY_HOST_FRAME_PENDING
    }

    /// `grid` goes to the program (``updateSurfaceSize(forceReport:justShown:drawingAhead:replacingAhead:revealResized:)``).
    /// A grid that changes is noted on the output lane, which says whether the program cleared its primary screen in
    /// answer to the grid before it. When it did, and a zoom moves this terminal's pane now, the terminal keeps its
    /// last picture for the program's repaint at this grid (``TerminalFramePresenter/keepsForRepaint(_:of:age:)``),
    /// on the top edge of its area (``keepAtTopForRepaint()``).
    /// The terminal's first grid is no change: nothing is noted for it.
    func gridGoes(_ grid: TerminalGridSize) {
        guard grid != frameOwnership.sentGrid else { return }
        let first = frameOwnership.sentGrid == nil
        frameOwnership.sentGrid = grid
        guard !first, let lane else { return }
        let clearedBefore = lane.gridWent()
        let zooms = (superview as? TerminalHostView)?.commitMotionZooms == true
        frameOwnership.keepsForRepaint = clearedBefore && zooms && !lane.showsAlternateScreen
        // The kept picture stays where it stood in its pane: the layout placed it before the zoom began.
        if frameOwnership.keepsForRepaint { keepAtTopForRepaint() }
    }
}
