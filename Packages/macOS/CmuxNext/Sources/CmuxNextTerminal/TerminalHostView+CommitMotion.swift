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
/// Ghostty, as a key resize's does (RESIZE P0 11). A full-screen program's terminal keeps its last whole picture over
/// a frame of the new size only until the program's whole picture or the motion's end
/// (``TerminalFramePresenter/ridesCommitMotion(_:)``). A primary-screen terminal shows its new size, reflowed, in the
/// motion's first commit, and takes no output until the motion's end (``TerminalOutputPause``, which replaces
/// cmux#72678's hold of every terminal's old picture): by then a program that answers within the motion has repainted,
/// and its erase and its repaint are parsed together.
extension TerminalHostView: PaneCommitMotionRiding {
    /// Whether a split, a close, a zoom or an unzoom moves this host's pane now: one has begun it and not ended
    /// (``TerminalFramePresenter/ridesCommitMotion(_:)``).
    var ridesCommitMotion: Bool { commitMotionRides > 0 }

    /// The surface may have its new size from this turn's layout, before the motion began: its grid goes now.
    public func paneCommitMotionDidBegin() {
        commitMotionRides += 1
        commitMotionGeneration &+= 1
        guard let current else { return }
        current.updateSurfaceSize()
        current.framePresenter?.refreshCommitMotion(for: current, generation: commitMotionGeneration)
        current.pauseOutputForCommitMotion()
    }

    /// A size the hold kept shows in the presenter's next pass, once no motion moves the pane: a waiting request runs one
    /// each refresh.
    public func paneCommitMotionDidEnd() {
        commitMotionRides = max(0, commitMotionRides - 1)
        // The session's, not the surface's: a replay can swap the surface while the pane moves.
        if commitMotionRides == 0 { current?.session?.outputPause.end() }
    }
}

/// A split, a close, a zoom or an unzoom shows in the frame at which its terminals' text is drawn at their new sizes
/// (Aziz, 2026-12-07: "make it atomic with the pane resizing"). The change's turn gave the surface its size ahead
/// (``drawAheadOfFollow(nextHostSize:keyPress:)``), and the renderer draws the reflow on its own thread, so by the next
/// frame tick it is usually drawn. When it is not (a loaded Mac), the change waits for it: at most
/// ``commitReportTicks`` frame ticks, then the terminal trails its pane as it did before. The wait is for Ghostty's own
/// reflow, never for the terminal's program, and nothing on the main thread blocks: each tick asks Ghostty once what it
/// has drawn (`ghostty_surface_host_frame`, no present).
extension TerminalHostView: PaneCommitSurface {
    /// The frame ticks a change waits for this terminal's reflow before it shows without it.
    static let commitReportTicks = 2

    public func commitWillResize(by change: CGSize, ready: @escaping @MainActor () -> Void) {
        commitReport = nil
        guard change != .zero, let current, current.reflowsForCommit else { return ready() }
        commitReport = (ready, 0)
    }

    public func commitStillAwaited() {
        guard var report = commitReport else { return }
        report.ticks += 1
        guard report.ticks < Self.commitReportTicks, let current, current.reflowsForCommit, !current.aheadIsDrawn else {
            commitReport = nil
            return report.ready()
        }
        commitReport = report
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
