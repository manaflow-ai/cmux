public import AppKit
public import CmuxNextDesign

/// A terminal rides its pane's move at a split, a close, a zoom or an unzoom: its surface has the new size in the frame
/// that shows the change, and the pane's clip moves over it.
///
/// A program that repaints its screen at a new grid (an agent's TUI, a full-screen program) first erases it, then draws
/// it again. Its grid went only once the new size's frame showed (60 to 90 ms into a zoom on cmux15), and from then the
/// frames showed the screen it erased: a pane that grew to the window showed its terminal empty near the motion's end
/// (Aziz, 2026-12-01: "the terminal disappears briefly towards the end of the full screen transition ... should keep
/// terminal alive until the very end of the transition"). From the move's begin its grid goes with the size asked of
/// Ghostty, as a key resize's does (RESIZE P0 11), and the surface keeps its last whole picture over a frame of the new
/// size only until the program's whole picture or the motion's end (``TerminalFramePresenter/ridesCommitMotion(_:)``):
/// by then a program that answers within the motion has repainted.
extension TerminalHostView: PaneCommitMotionRiding {
    /// Whether a split, a close, a zoom or an unzoom moves this host's pane now: one has begun it and not ended
    /// (``TerminalFramePresenter/ridesCommitMotion(_:)``).
    var ridesCommitMotion: Bool { commitMotionRides > 0 }

    /// The surface may have its new size from this turn's layout, before the motion began: its grid goes now.
    public func paneCommitMotionDidBegin() {
        commitMotionRides += 1
        current?.updateSurfaceSize()
    }

    /// A size the hold kept shows in the presenter's next pass, once no motion moves the pane: a waiting request runs one
    /// each refresh.
    public func paneCommitMotionDidEnd() {
        commitMotionRides = max(0, commitMotionRides - 1)
    }
}

/// An unzoom shows the terminal's last frame at its old size while the pane's clip closes: the frame that the
/// surface's layer shows now, by reference. No pixel is copied, and nothing is asked on a frame.
///
/// The surface draws its text at the pane's new size from the frame that shows the unzoom, on that same layer, under
/// the last frame. A see-through window's surface draws no ground, so both would show: the last frame names the
/// layer as its live one, and the motion keeps it clear for its time.
extension TerminalHostView: PaneCommitMotionLastFrameGiving {
    public var paneCommitMotionLastFrame: PaneCommitMotionLastFrame? {
        guard let surface = current, let layer = surface.layer, let frame = surface.presentedFrame else { return nil }
        return PaneCommitMotionLastFrame(contents: frame, gravity: layer.contentsGravity, scale: layer.contentsScale,
                                         rect: convert(surface.bounds, from: surface), live: layer)
    }
}
