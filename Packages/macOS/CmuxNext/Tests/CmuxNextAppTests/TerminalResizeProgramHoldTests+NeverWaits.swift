import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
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
        // The terminal trails its pane past the tick's own presenter pass and commit (review of f7d99d41, finding 4): the
        // program's last picture at its old size, top-left in the grown pane, its frame held for the program's redraw.
        // Judged only while the hold runs: its bound counts display refreshes from the grid's send (review of 0851aa7d).
        await TerminalKeyResizeFrameTests.commit()
        let presenter = TerminalFramePresenter.forWindow(screen.window)
        let sent = max(view.frameOwnership.aheadSentEpoch ?? 0, view.frameOwnership.gridSentEpoch ?? 0)
        if presenter.currentEpoch &- sent < TerminalFramePresenter.resizeHoldTicks {
            #expect(presenter.isWaiting(view), "p2's new size does not wait for its program's redraw")
            #expect(view.bounds.size == oldSurface,
                    "p2's terminal took its new size \(TerminalKeyResizeFrameTests.text(view.bounds.size)) before its program redrew (was \(TerminalKeyResizeFrameTests.text(oldSurface)))")
            if let wanted = view.frameOwnership.wanted {
                #expect(view.frame.minX == wanted.minX && view.frame.maxY == wanted.maxY, "p2's held terminal \(view.frame) is not top-left in \(wanted)")
            }
        } else {
            print("SETUP: the host ran past p2's hold (\(presenter.currentEpoch &- sent) refreshes since its grid): its trail is not judged")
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

    /// Review of f7d99d41 (finding 1): a held key repeats faster than a busy program redraws, so a press's snap can show
    /// while the last press's terminal frame still waits for its program. When that frame lands, the new press's size goes
    /// to Ghostty with its grid to the program and waits for the redraw at it, as a drag's does. Before, its grid went
    /// only after its size showed, so that frame showed the program's last picture padded or clipped at the new size.
    /// p1 | p2 full-screen programs that print nothing on their own; Reduce Motion on; Ctrl-Shift-H on p2, then in the turn
    /// of its snap's tick (no refresh between) a second Ctrl-Shift-H, its pass and its snap's tick; then p2's program
    /// redraws at the first press's grid.
    @Test func aSnappedKeyPressWhileTheLastPressesFrameWaitsSendsItsGridBeforeItsSizeShows() async throws {
        let screen = try await Self.ringScreen(RingProgram(redraws: false))
        defer { screen.close() }
        screen.root.context.reduceMotionOverride = true
        let presenter = TerminalFramePresenter.forWindow(screen.window)
        let session = screen.sessions[1], view = session.surfaceView, io = screen.ios[1]
        // The grids p2 reports, recorded on the main thread in the report's turn (the PTY's own record is a hop later).
        let owner = try #require(session.io as? AnnouncingTerminalIO, "SETUP: p2's IO does not record its reports")
        let lastGrid = { owner.reports.withLock { $0.last?.grid } }
        try #require(PaneResize.press("p2", .left, model: screen.model, view: screen.root), "Ctrl-Shift-H on p2 moved nothing")
        await TerminalKeyResizeFrameTests.commit() // the key's turn, its presenter pass and its commit
        // Its frame drawn and its grid gone (a grid of a refresh that already sent one goes at the next, review of 929b74ac).
        let drawn = await TerminalKeyResizeFrameTests.commits(screen, seconds: 2) { _ in
            view.frameOwnership.ahead != nil && view.hostFrame(present: false) == GHOSTTY_HOST_FRAME_READY && !view.gridReports.isWaiting
        }
        try #require(drawn, "SETUP: Ghostty drew no frame of p2's first press before its tick, or its grid never went (state \(view.hostFrame(present: false).rawValue), grid waiting \(view.gridReports.isWaiting))")
        let first = try #require(view.fittedGrid, "SETUP: p2 fits no grid at its first press's size")
        try #require(lastGrid() == first, "p2's first grid \(first) did not go to its program with its size (last \(String(describing: lastGrid())))")
        let sent = max(view.frameOwnership.aheadSentEpoch ?? 0, view.frameOwnership.gridSentEpoch ?? 0)
        // One turn: the first snap's tick, the second press, its pass and its snap's tick.
        _ = screen.root.advanceFrame(1.0 / 120)
        screen.root.layoutSubtreeIfNeeded() // sync-layout: the stepped frame's own layout pass, as the frame tick runs it
        let firstSize = try #require(view.frameOwnership.inFlight, "p2's first snap asked no frame at its tick: the press waited for its program's redraw")
        // Timing (review of 929b74ac, finding 2): a host that drew the first size after its hold's bound shows it in this
        // turn's pass, so no frame waits when the second press comes.
        guard presenter.currentEpoch &- sent < TerminalFramePresenter.resizeHoldTicks else {
            print("SETUP: the host ran past the first press's hold before its tick (\(presenter.currentEpoch &- sent) refreshes since its grid): the second press is not judged")
            return
        }
        try #require(PaneResize.press("p2", .left, model: screen.model, view: screen.root), "the second Ctrl-Shift-H moved nothing")
        presenter.pass()
        _ = screen.root.advanceFrame(1.0 / 120)
        screen.root.layoutSubtreeIfNeeded() // sync-layout: the stepped frame's own layout pass, as the frame tick runs it
        let second = try #require(view.frameOwnership.wanted?.size, "SETUP: p2 wants no size")
        try #require(second.width > firstSize.width && view.frameOwnership.inFlight == firstSize,
                     "the second snap did not show while the first frame waited for its program (in flight \(String(describing: view.frameOwnership.inFlight)), wanted \(TerminalKeyResizeFrameTests.text(second)))")

        // p2's program redraws at the first grid: that frame lands, and the second size goes to Ghostty.
        io.send(.output(Self.ring(cols: first.columns, rows: first.rows)))
        var gridFirst: Bool?, held = false
        _ = await TerminalKeyResizeFrameTests.commits(screen, seconds: 2) { _ in
            let gridSent = lastGrid().map { $0 != first } == true
            let shown = view.bounds.size == second
            if gridFirst == nil, gridSent || shown { (gridFirst, held) = (gridSent && !shown, presenter.isWaiting(view)) }
            return gridFirst != nil
        }
        #expect(gridFirst == true,
                "p2's second size showed before its grid reached the program (last grid \(String(describing: lastGrid())), terminal at \(TerminalKeyResizeFrameTests.text(view.bounds.size))): the program's last picture showed at the new size")
        #expect(held && view.programHoldTicks == TerminalFramePresenter.resizeHoldTicks,
                "p2's second size does not wait for its program's redraw (waiting \(held), hold \(view.programHoldTicks))")
        if let grid = lastGrid() { io.send(.output(Self.ring(cols: grid.columns, rows: grid.rows))) }
        await TerminalKeyResizeFrameTests.settle(screen)
        #expect(TerminalKeyResizeFrameTests.showsItsOwnFrame(session), "p2's terminal does not rest at its own frame")
    }
}
