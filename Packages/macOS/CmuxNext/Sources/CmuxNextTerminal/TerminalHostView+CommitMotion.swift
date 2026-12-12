public import AppKit
public import CmuxNextDesign

/// A terminal rides its pane's move at a split, a close, a zoom or an unzoom: its surface has the new size in the frame
/// that shows the change, and the pane's clip moves over it.
///
/// From the move's begin its grid goes to the program with the size asked of Ghostty, as a key resize's does (RESIZE
/// P0 11), so the program hears its new size at once. Nothing waits for what the program does with it
/// (``TerminalFramePresenter/ridesCommitMotion(_:)``): Ghostty's frame of the new size shows with its bounds in the
/// commit that changes the pane, and what the program draws after it shows as it comes. One bounded case keeps the
/// last picture instead: a zoom over a program seen to clear its primary screen at a new grid
/// (``TerminalFramePresenter/keepsForRepaint(_:of:age:)``).
extension TerminalHostView: PaneCommitMotionRiding {
    /// Whether a split, a close, a zoom or an unzoom moves this host's pane now: one has begun it and not ended.
    var ridesCommitMotion: Bool { commitMotionRides > 0 }

    /// The move that begins is a zoom: the grid that goes at its begin may keep the terminal's last picture for its
    /// program's repaint (``TerminalSurfaceView/gridGoes(_:)``).
    public func paneCommitMotionWillZoom() {
        commitMotionZooms = true
    }

    /// The surface may have its new size from this turn's layout, before the motion began: its grid goes now.
    public func paneCommitMotionDidBegin() {
        commitMotionRides += 1
        current?.updateSurfaceSize()
    }

    /// Any end ends a zoom's keep: a picture kept for a program's repaint shows its new size from the next commit.
    public func paneCommitMotionDidEnd() {
        commitMotionRides = max(0, commitMotionRides - 1)
        commitMotionZooms = false
        current?.frameOwnership.keepsForRepaint = false
    }
}

/// A split, a close, a zoom or an unzoom shows in the frame at which its terminals' frames of their new sizes are drawn
/// (Aziz, 2026-12-07: "make it atomic with the pane resizing and introduction of new panes ... terminal change should be
/// instant"). The change's turn gave the surface its size ahead (``drawAheadOfFollow(nextHostSize:keyPress:)``), and
/// Ghostty's renderer draws it on its own thread: the primary screen's reflow at the new grid, or a program-drawn
/// screen's last picture at the new size. By the next frame tick it is usually drawn. When it is not (a loaded Mac),
/// the change waits for it: at most ``commitReportTicks`` frame ticks, then the terminal trails its pane, its last
/// picture at its old size, until the frame comes. A change that shows sooner (its screen's bound came, or the screen
/// settles) has the terminal's report then, so a terminal's pane never shows its ground for it. The wait is for
/// Ghostty's own frame, never for the terminal's program, and nothing on the main thread blocks: each tick asks
/// Ghostty once what it has drawn (`ghostty_surface_host_frame`, no present).
extension TerminalHostView: PaneCommitSurface {
    /// The frame ticks a change waits for this terminal's frame of its new size before it shows without it: its first
    /// tick, at which it shows in any case, and one more. This is the whole wait. 0: no change ever waits for a
    /// terminal, and one whose frame is not drawn at the first tick trails its pane for a frame. A debug or bench
    /// launch takes another count from `CMUX_NEXT_COMMIT_REPORT_TICKS`, so one app can film the wait on and off.
    static let commitReportTicks: Int = {
        #if DEBUG || CMUX_BENCH_HOOKS
        if let ticks = ProcessInfo.processInfo.environment["CMUX_NEXT_COMMIT_REPORT_TICKS"].flatMap({ Int($0) }) { return max(0, ticks) }
        #endif
        return 2
    }()

    public func commitWillResize(by change: CGSize, ready: @escaping @MainActor () -> Void) {
        commitWait.report = nil
        // A key press's snap (Reduce Motion, pane animations off) waits for nothing (the rule of 2026-11-28): only a
        // split, a close, a zoom or an unzoom waits here.
        guard Self.commitReportTicks > 0, change != .zero, !aheadOfKeyResize, let current, current.drawsForCommit else { return ready() }
        commitWait.report = (ready, 0)
    }

    public func commitStillAwaited(showsNow: Bool) {
        guard var report = commitWait.report else { return }
        report.ticks += 1
        guard !showsNow, report.ticks < Self.commitReportTicks, let current, current.drawsForCommit, !current.aheadIsDrawn else {
            commitWait.report = nil
            return report.ready()
        }
        commitWait.report = report
        commitWait.waits += 1
    }

    /// The change shows in this step, its panes placed: each terminal of this window whose frame of its new size is
    /// drawn shows it now, with its bounds (``TerminalFramePresenter/passWithChange()``), and this one's first frame,
    /// when it is drawn and not shown yet (``TerminalFramePresenter/showFirstFrameWithChange(_:)``: a split's new pane).
    public func commitDidShow() {
        guard let window else { return }
        let presenter = TerminalFramePresenter.forWindow(window)
        presenter.passWithChange()
        if let current { presenter.showFirstFrameWithChange(current) }
    }

    /// A terminal that shows no frame yet and whose first one Ghostty has not drawn (a split's new pane, just made):
    /// the change that brings its pane in waits for that frame, inside its own bound. A drawn frame is not waited
    /// for: it shows in the change's step (``commitDidShow()``). Nothing waits for a terminal whose frames this
    /// window's commit does not own, for a hidden one, or when no change waits for terminals (``commitReportTicks`` 0).
    /// One ask of Ghostty, no present (``TerminalSurfaceView/awaitsFirstFrame``).
    public var commitAwaitsFirstPicture: Bool {
        guard Self.commitReportTicks > 0, let current else { return false }
        return current.awaitsFirstFrame
    }
}

/// A layout change's wait for one terminal's frame of its new size (``TerminalHostView/commitWillResize(by:ready:)``).
struct TerminalCommitWait {
    /// The report the change waits for, and the frame ticks it has waited.
    var report: (ready: @MainActor () -> Void, ticks: Int)?
    /// The frame ticks at which a change waited on for this terminal's frame, cumulative (`debug.motion`'s trace: how
    /// often the wait is taken).
    var waits = 0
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
