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
/// Ghostty, as a key resize's does (RESIZE P0 11). At a zoom or an unzoom the surface keeps its last whole picture over a
/// frame of the new size only until the program's whole picture or the motion's end; a split's or a close's surface shows
/// its reflow at once (``TerminalFramePresenter/holdsForCommitMotion(_:requested:at:)``).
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

    /// The act that moves this host's pane keeps its last whole picture (a zoom, an unzoom) or shows each new frame (a
    /// split, a close) (``TerminalFramePresenter/holdsForCommitMotion(_:requested:at:)``). Each act sets it before its
    /// begin, so a value from an act that ended is never read.
    public func paneCommitMotionKeepsLastPicture(_ keeps: Bool) {
        commitMotionKeepsPicture = keeps
    }
}

/// An unzoom shows the terminal's last frame at its old size while the pane's clip closes: the frame that the
/// surface's layer shows now, by reference. No pixel is copied, and nothing is asked on a frame. The picture does not
/// change in the motion: the motion takes it in the turn that gives the surface its new size, and the renderer draws
/// each frame of another size into a new target (a new IOSurface), never into one it drew at the old size. The motion
/// hides the surface under the picture while it shows: in a see-through window the picture's ground is clear.
extension TerminalHostView: PaneCommitMotionLastFrameGiving {
    public var paneCommitMotionLastFrame: PaneCommitMotionLastFrame? {
        guard let surface = current, let layer = surface.layer, let frame = surface.presentedFrame else { return nil }
        return PaneCommitMotionLastFrame(contents: frame, gravity: layer.contentsGravity, scale: layer.contentsScale,
                                         rect: convert(surface.bounds, from: surface))
    }
}
