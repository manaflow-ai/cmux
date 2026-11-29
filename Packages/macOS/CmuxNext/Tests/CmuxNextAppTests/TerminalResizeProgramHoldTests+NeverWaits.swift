import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import GhosttyNextKit
import Testing

/// `TerminalResizeProgramHoldTests`, the user's rule (2026-11-28): "resizing windows or panes should never be blocked
/// by waiting for something for any reason". A key resize whose frames snap (Reduce Motion, or pane animations off)
/// shows its new layout at the next frame tick, whatever its terminals' programs did. A full-screen program that has not
/// redrawn at its new grid by then trails its pane, as in a divider drag: its terminal keeps the program's last picture
/// at its old size, top-left in the pane, until the redraw or the hold's bound (``TerminalFramePresenter/resizeHoldTicks``).
///
/// Before this change, RESIZE P0 20 and 21 (Lawrence m55: the pane and its terminal show the new size together) held the
/// whole snap, the divider and every pane with it, until the program redrew, for up to that bound and one refresh more.
extension TerminalResizeProgramHoldTests {
    /// p1 | p2 full-screen programs, busy at the press (they print nothing after a resize); Ctrl-Shift-H grows p2. The key's
    /// turn ends, Ghostty draws p2's new size, and the next frame tick shows the grown pane with p2's terminal still at
    /// its old size, top-left. The program then redraws, and its terminal takes its pane's new size.
    @Test(arguments: [true, false])
    func aSnappedKeyResizeOverAProgramThatHasNotRedrawnShowsAtTheNextFrameTick(reduceMotion: Bool) async throws {
        let screen = try await Self.ringScreen(RingProgram(redraws: false))
        defer { screen.close() }
        screen.root.context.reduceMotionOverride = reduceMotion ? true : nil
        let paneAnimations = DesignSettings.shared.paneAnimations
        if !reduceMotion { DesignSettings.shared.paneAnimations = false }
        defer { DesignSettings.shared.paneAnimations = paneAnimations }
        try #require(screen.root.context.reduceMotion || !screen.root.context.animatesPaneLayout, "SETUP: the press would spring")
        let session = screen.sessions[1], view = session.surfaceView, host = session.view
        let oldHost = host.bounds.size, oldSurface = view.bounds.size
        let presents = Presents(screen)
        defer { presents.stop() }

        try #require(PaneResize.press("p2", .left, model: screen.model, view: screen.root), "Ctrl-Shift-H on p2 moved nothing")
        await TerminalKeyResizeFrameTests.commit() // the key's turn, its presenter pass and its commit
        let drawn = await TerminalKeyResizeFrameTests.commits(screen, seconds: 2) { _ in
            view.frameOwnership.ahead != nil && view.hostFrame(present: false) == GHOSTTY_HOST_FRAME_READY
        }
        try #require(drawn, "SETUP: Ghostty drew no frame of p2's new size before the tick (state \(view.hostFrame(present: false).rawValue))")

        _ = screen.root.advanceFrame(1.0 / 120)
        screen.root.layoutSubtreeIfNeeded() // sync-layout: the stepped frame's own layout pass, as the frame tick runs it
        #expect(host.bounds.width > oldHost.width,
                "the next frame tick did not show p2's grown pane (\(TerminalKeyResizeFrameTests.text(host.bounds.size))): the press waited for its program's redraw")
        #expect(!screen.root.screenViews.values.contains { $0.frameInput.snapWaitsForContent },
                "the press still waits after its first frame tick")
        // The terminal trails its pane: the program's last picture at its old size, top-left in the grown pane.
        #expect(view.bounds.size == oldSurface,
                "p2's terminal took its new size \(TerminalKeyResizeFrameTests.text(view.bounds.size)) before its program redrew (was \(TerminalKeyResizeFrameTests.text(oldSurface)))")
        if let wanted = view.frameOwnership.wanted {
            #expect(view.frame.minX == wanted.minX && view.frame.maxY == wanted.maxY, "p2's held terminal \(view.frame) is not top-left in \(wanted)")
        }

        // The program redraws at the grid its PTY got: its terminal shows that redraw at the new size.
        let grid = try #require(screen.ios[1].resizes.last, "SETUP: p2's PTY got no grid")
        screen.ios[1].send(.output(Self.ring(cols: grid.columns, rows: grid.rows)))
        let caught = await TerminalKeyResizeFrameTests.commits(screen, seconds: 2) { _ in TerminalKeyResizeFrameTests.showsItsOwnFrame(session) }
        #expect(caught, "p2's terminal did not take its pane's new size after its program redrew")
        await TerminalKeyResizeFrameTests.settle(screen)
        // Whether p2's redraw came within the hold's bound depends on the host's speed: diagnostics only.
        print("snapped key resize, reduce motion \(reduceMotion): p2 size-only presents \(presents.sizeOnly.filter { $0.hasPrefix("p2:") })")
    }
}
