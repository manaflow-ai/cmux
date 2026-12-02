public import AppKit
public import CmuxNextDesign

/// A terminal rides its pane's move at a split, a close, a zoom or an unzoom: its surface has the new size in the frame
/// that shows the change, and the pane's clip moves over it.
///
/// A program that repaints its screen at a new grid (a full-screen program, an agent's TUI) first clears it, then draws
/// it again. Its grid went only once the new size's frame showed (60 to 90 ms into a zoom on cmux15), so that frame and
/// the next ones showed the screen it cleared: a pane that grew to the window showed its terminal empty near the
/// motion's end (Aziz, 2026-12-01: "the terminal disappears briefly towards the end of the full screen transition ...
/// should keep terminal alive until the very end of the transition"). From the move's begin its grid goes with the size
/// asked of Ghostty, as a key resize's does (RESIZE P0 11), so the program repaints before that frame; on a program-drawn
/// screen a frame of the new size only waits for the program's whole picture or the motion's end
/// (``TerminalFramePresenter/holdsForCommitMotion(_:)``).
extension TerminalHostView: PaneCommitMotionRiding {
    /// The surface may have its new size from this turn's layout, before the motion began: its grid goes now.
    public func paneCommitMotionDidBegin() {
        ridesCommitMotion = true
        current?.updateSurfaceSize()
    }

    /// A size the hold kept shows in the presenter's next pass: a waiting request runs one each refresh.
    public func paneCommitMotionDidEnd() {
        ridesCommitMotion = false
    }
}

/// An unzoom shows the terminal's last frame at its old size while the pane's clip closes: the frame that the
/// surface's layer shows now, by reference. No pixel is copied, and nothing is asked on a frame.
extension TerminalHostView: PaneCommitMotionLastFrameGiving {
    public var paneCommitMotionLastFrame: PaneCommitMotionLastFrame? {
        guard let surface = current, let layer = surface.layer, let frame = surface.presentedFrame else { return nil }
        return PaneCommitMotionLastFrame(contents: frame, gravity: layer.contentsGravity, scale: layer.contentsScale,
                                         rect: convert(surface.bounds, from: surface))
    }
}
