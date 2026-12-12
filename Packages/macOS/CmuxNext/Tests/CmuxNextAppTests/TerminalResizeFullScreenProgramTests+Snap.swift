import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDesign
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import Testing

/// `TerminalResizeFullScreenProgramTests` for a key press whose frames snap (Reduce Motion, or pane animations off).
/// The user's rule (2026-11-28): "resizing windows or panes should never be blocked by waiting for something for any
/// reason". Such a press shows its new layout at the next frame tick, whatever its terminals' programs did, and each
/// terminal takes its pane's size with the frame Ghostty drew at it: in that tick's own commit when the frame is drawn
/// by then (the key's turn asked it, with its grid to the PTY), else in the first presenter pass that finds it drawn. A
/// full-screen program that has not redrawn shows its last page at the new size, clipped or padded, until it does.
///
/// Before, the pane showed at that tick and its terminal kept its old size, top-left in the pane, for up to 3 refreshes
/// from its grid's send: its drawn frame of the new size waited for the program's redraw.
extension TerminalResizeFullScreenProgramTests {
    /// p1 | p2 full-screen programs; Ctrl-Shift-H grows p2 (p1 gets narrower). The key's turn ends, Ghostty draws each
    /// terminal's new size, and the next frame tick shows the panes with their terminals at their sizes in that tick's
    /// own commit. Red before for a program that redraws late or never: the terminals trailed their panes.
    @Test(arguments: Redraw.allCases, [true, false])
    func aSnappedKeyPressShowsItsTerminalsAtTheirPanesSizeAtTheNextFrameTick(redraw: Redraw, reduceMotion: Bool) async throws {
        let program = Program(redraw)
        let screen = try await Self.fullScreen(program)
        defer { screen.close() }
        screen.root.context.reduceMotionOverride = reduceMotion ? true : nil
        let paneAnimations = DesignSettings.shared.paneAnimations
        if !reduceMotion { DesignSettings.shared.paneAnimations = false }
        defer { DesignSettings.shared.paneAnimations = paneAnimations }
        let snaps = screen.root.context.reduceMotion || !screen.root.context.animatesPaneLayout
        try #require(snaps, "SETUP: the press would spring")
        let before = screen.sessions.map { $0.surfaceView.fittedGrid }
        let host = screen.sessions[1].view
        let oldHost = host.bounds.size
        let watch = Watch(screen)
        defer { watch.stop() }

        try #require(PaneResize.press("p2", .left, model: screen.model, view: screen.root), "Ctrl-Shift-H on p2 moved nothing")
        await Rig.commit() // the key's turn, its presenter pass and its commit
        // Ghostty draws each terminal's new size (asked in the key's turn, with its grid to the PTY) before the tick.
        await watch.draws()
        let ahead = screen.sessions.filter { $0.surfaceView.frameOwnership.ahead != nil }
        let p2Ahead = ahead.contains { $0 === screen.sessions[1] }
        try #require(p2Ahead, "SETUP: the press drew no size ahead for p2")
        program.redrawIfDue(screen)
        _ = await Rig.stepFrame(screen) // the tick that shows the snap: its layout, its presenter pass and its commit
        let grown = host.bounds.width > oldHost.width
        #expect(grown, "the next frame tick did not show p2's grown pane (\(Rig.text(oldHost)) -> \(Rig.text(host.bounds.size)))")
        let waits = screen.root.screenViews.values.contains { $0.frameInput.snapWaitsForContent }
        #expect(!waits, "the press still waits after its first frame tick")
        // Each frame was drawn before the tick, so the tick's own pass presents it with its bounds. Judged when nothing
        // else draws at the tick: Ghostty may be drawing the redraw of a program that redraws at once just then.
        let trailing = ahead.filter { !Self.atItsPanesSize($0) }.map { Rig.text($0.surfaceView.bounds.size) }
        if redraw == .atOnce {
            print("RESIZE snapped key press, redraw at once: terminals not at their sizes in the tick's own commit \(trailing)")
        } else {
            #expect(trailing.isEmpty,
                    "\(trailing.count) terminals whose new size Ghostty had drawn did not take it in the commit of the tick that showed their panes (they kept \(trailing)): they waited for their program")
        }
        await watch.frame("the snap's tick")
        try await Self.check(watch, screen, program, before: before,
                             what: "snapped key press (reduce motion \(reduceMotion)), redraw \(redraw)", frames: 1)
    }

    /// A real key event and the next display tick can run in one wake of the main run loop, with no presenter pass
    /// between them, so the tick finds the size drawn ahead not yet sent to Ghostty (RESIZE P0 21: films of real key
    /// presses under Reduce Motion, 1x at 120 Hz). The tick shows the panes at their new sizes all the same; each
    /// terminal's placement asks Ghostty for its size then, with its grid to the PTY, and the terminal takes that size
    /// as soon as its frame is drawn. Red before: it kept its old size for the 3 refreshes its busy program had to redraw.
    /// p1 | p2 full-screen programs that print nothing after a resize; Reduce Motion on; Ctrl-Shift-L on p2 twice (p2
    /// gets narrower, p1 wider), each press's frame tick in the key's own run loop turn.
    @Test func aSnappedPressTickedInTheKeysOwnTurnShowsItsPanesAtThatTick() async throws {
        let program = Program(.never)
        let screen = try await Self.fullScreen(program)
        defer { screen.close() }
        screen.root.context.reduceMotionOverride = true
        let before = screen.sessions.map { $0.surfaceView.fittedGrid }
        let watch = Watch(screen)
        defer { watch.stop() }
        for press in 1...2 {
            let sizes = screen.sessions.map { $0.view.bounds.size }
            try #require(PaneResize.press("p2", .right, model: screen.model, view: screen.root), "press \(press): Ctrl-Shift-L on p2 moved nothing")
            // The tick runs in the key's own turn, before the presenter's pass (a real key and a display tick in one wake).
            _ = screen.root.advanceFrame(1.0 / 120)
            screen.root.layoutSubtreeIfNeeded() // sync-layout: the stepped frame's own layout pass, as the frame tick runs it
            let moved = screen.sessions.map { $0.view.bounds.size }
            let shown = moved[1].width < sizes[1].width && moved[0].width > sizes[0].width
            #expect(shown, "press \(press): the tick in the key's own turn did not show the panes at their new sizes (\(sizes) -> \(moved))")
            await Rig.commit() // the turn's end: its presenter pass and its commit
            await watch.frame("press \(press)")
            await Rig.settle(screen)
        }
        try await Self.check(watch, screen, program, before: before, what: "snapped presses ticked in their keys' turns", frames: 2)
    }

    /// A held key repeats inside one display refresh: a second snapped press comes in the turn of the first press's
    /// tick. Its size goes to Ghostty when the first press's frame lands (in that turn's pass), and its grid to the PTY
    /// at once, or at the next refresh when a grid already went in this one (``TerminalGridReportCoalescer``: one grid
    /// per refresh). The size's frame does not wait for that grid either: it shows as soon as Ghostty drew it, so it
    /// can show up to one refresh before its PTY has the grid, with the program's last picture clipped or padded as
    /// for any size the program has not drawn. That is printed here, not judged. Judged: no drawn frame is kept, the
    /// terminals rest at their panes' sizes and each PTY ends at its view's grid. Red before: the first size's frame,
    /// then the second's, waited for the program.
    /// p1 | p2 full-screen programs that print nothing after a resize; Reduce Motion on; Ctrl-Shift-H on p2, then in the
    /// turn of its snap's tick (no refresh between) a second Ctrl-Shift-H, its presenter pass and its snap's tick.
    @Test func aSecondSnappedPressInTheTurnOfTheFirstsTickShowsAsSoonAsItIsDrawn() async throws {
        let screen = try await Self.fullScreen(Program(.never))
        defer { screen.close() }
        screen.root.context.reduceMotionOverride = true
        let presenter = TerminalFramePresenter.forWindow(screen.window)
        let session = screen.sessions[1], view = session.surfaceView
        let watch = Watch(screen)
        defer { watch.stop() }

        try #require(PaneResize.press("p2", .left, model: screen.model, view: screen.root), "Ctrl-Shift-H on p2 moved nothing")
        await Rig.commit() // the key's turn, its presenter pass and its commit
        await watch.draws()
        let first = try #require(view.frameOwnership.ahead, "SETUP: p2's first press drew no size ahead")
        // One turn: the first snap's tick, the second press, its pass and its snap's tick.
        _ = screen.root.advanceFrame(1.0 / 120)
        screen.root.layoutSubtreeIfNeeded() // sync-layout: the stepped frame's own layout pass, as the frame tick runs it
        try #require(PaneResize.press("p2", .left, model: screen.model, view: screen.root), "the second Ctrl-Shift-H moved nothing")
        presenter.pass()
        _ = screen.root.advanceFrame(1.0 / 120)
        screen.root.layoutSubtreeIfNeeded() // sync-layout: the stepped frame's own layout pass, as the frame tick runs it
        let second = try #require(view.frameOwnership.wanted?.size, "SETUP: p2 wants no size")
        let wider = second.width > first.width
        try #require(wider, "SETUP: the second press did not grow p2 past the first (\(Rig.text(first)) -> \(Rig.text(second)))")
        await Rig.commit() // the turn's end: its presenter pass and its commit
        await watch.frame("the second snap")
        await Rig.settle(screen)
        watch.stop()

        print("RESIZE two snapped presses in one turn: frames of a new size presented before their PTY had the grid \(watch.gridless)")
        #expect(watch.undrawn.isEmpty, "SETUP: Ghostty did not draw a size in 2 s: \(watch.undrawn)")
        #expect(watch.kept.isEmpty, "the presenter kept a frame Ghostty had drawn at its pane's size: it waited for its grid's send or its program: \(watch.kept)")
        #expect(watch.notAtItsSize.isEmpty,
                "\(watch.notAtItsSize.count) terminals did not show their pane's size once Ghostty drew it (bounds, its pane's): \(watch.notAtItsSize)")
        let rests = view.bounds.size == second && Rig.showsItsOwnFrame(session)
        #expect(rests, "p2 does not rest at the second press's size \(Rig.text(second)): \(Rig.text(view.bounds.size))")
        let ends = Rig.ptyEndsAtItsViewsGrid(screen)
        #expect(ends.isEmpty, "a PTY does not end at its view's grid: \(ends)")
    }
}
