public import AppKit
public import CmuxNextDesign

/// A terminal rides its pane's move at a split, a close or a zoom: its surface has the new size in the frame that
/// shows the change, and the pane's clip moves over it.
///
/// Its program gets the new grid while the pane moves, and a program that repaints its screen at a new grid (a
/// full-screen program, an agent's TUI) first clears it, then draws it again tens of milliseconds later. Ghostty draws
/// each step, and a pane that grew to the window in a zoom showed its terminal empty near the motion's end (Aziz,
/// 2026-12-01: "the terminal disappears briefly towards the end of the full screen transition ... should keep terminal
/// alive until the very end of the transition"). From the move's begin to its end the surface keeps its last whole
/// picture: a frame of the new size shows only once the program drew a whole picture at its grid, or at the end
/// (``TerminalFramePresenter/ridesCommitMotion(_:)``, ``TerminalFramePresenter``).
extension TerminalHostView: PaneCommitMotionRiding {
    public func paneCommitMotionDidBegin() {
        ridesCommitMotion = true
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
