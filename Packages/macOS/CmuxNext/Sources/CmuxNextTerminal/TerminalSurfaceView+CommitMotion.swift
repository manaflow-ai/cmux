import AppKit
import GhosttyNextKit

/// What a terminal does while a split, a close, a zoom or an unzoom moves its pane (``TerminalHostView``
/// `paneCommitMotionDidBegin()`, ``TerminalFramePresenter/ridesCommitMotion(_:)``).
extension TerminalSurfaceView {
    /// Whether this terminal keeps its last whole picture, at its old size, over a frame of its new size only while its
    /// pane moves: a full-screen program draws its screen (Ghostty's alternate screen: vim, htop, less, tmux), so that
    /// frame is the program's last picture clipped or padded, and the program's whole picture at the new grid replaces
    /// it as soon as it is drawn. A primary screen's frame of the new size is Ghostty's reflow at the final grid: it
    /// shows at once. Lock-free (``TerminalOutputLane/showsAlternateScreen``): the presenter's pass reads it.
    var keepsPictureForProgram: Bool { lane?.showsAlternateScreen == true } // perf-hot: 1ms motion-frame

    /// Its pane's move begins and this terminal shows a new size in it: its output waits for the move's end
    /// (``TerminalOutputPause``), so the frames of the move show the reflow at the new size and never a screen its
    /// program erased to repaint. Not a terminal that shows nothing yet (a split's new pane: its first content comes at
    /// once), one that keeps its size (no program answers a grid it already has), or a full-screen program's (its
    /// picture is held for the program's own, which must be parsed to show).
    /// Whether a layout change may wait for this terminal's frame at its new size: its window's commit owns its frame,
    /// it shows, and the frame is Ghostty's own reflow (the primary screen), not a program's picture.
    var reflowsForCommit: Bool { frameOwnership.embedderPresents && isShown && surface != nil && !keepsPictureForProgram }

    /// Whether the size drawn ahead for the next commit has its frame: Ghostty has the size and is past drawing it. A
    /// size that has not gone to Ghostty yet (it goes after its turn's pass) is not drawn; none at all is nothing to
    /// wait for.
    var aheadIsDrawn: Bool {
        if frameOwnership.pendingAhead != nil { return false }
        guard frameOwnership.ahead != nil else { return true }
        return hostFrame(present: false) != GHOSTTY_HOST_FRAME_PENDING
    }

    /// A key or committed text goes to the program: its echo does not wait for the pane's move.
    func endOutputPauseForInput() {
        guard let pause = session?.outputPause, pause.isPaused else { return }
        pause.endForInput()
    }

    func pauseOutputForCommitMotion() {
        guard frameOwnership.embedderPresents, awaitsSizedFrame, !keepsPictureForProgram, let session else { return }
        let state = hostFrame(present: false)
        guard state != GHOSTTY_HOST_FRAME_NONE, state != GHOSTTY_HOST_FRAME_HIDDEN else { return }
        session.outputPause.begin()
    }
}
