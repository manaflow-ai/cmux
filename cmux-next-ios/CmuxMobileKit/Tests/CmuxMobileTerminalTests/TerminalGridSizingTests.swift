import CoreGraphics
import Testing
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-04, reversing the 2026-11-15 no-resize call: a full-screen
/// app gets the rows above the soft keyboard (one debounced resize per
/// settled move, the app redraws its own screen); a shell keeps the
/// keyboard-down rows and never resizes for the keyboard.
@Suite struct TerminalGridSizingTests {
    typealias Size = TerminalResizeSettle.Size
    let resting: CGFloat = 676, top: CGFloat = 62, cell: CGFloat = 16.4

    private var sizing: TerminalGridSizing { TerminalGridSizing(cellHeight: cell) }

    /// One layout pass of the page: what the controller measures and feeds
    /// to the settle. The keyboard moves `stackTop` (the stack rides it); a
    /// full-screen app's rows read it, a shell's the resting top.
    private struct Page {
        var restingStackTop: CGFloat
        var chromeTop: CGFloat
        var columns: Int
        var stackTop: CGFloat
        var isTUI = false
        func size(cell: CGFloat) -> Size {
            Size(columns: columns, rows: TerminalGridSizing(cellHeight: cell).rows(stackTop: isTUI ? stackTop : restingStackTop, chromeTop: chromeTop))
        }
    }

    @Test func keyboardDownGivesTheRestingRows() {
        #expect(sizing.rows(stackTop: resting, chromeTop: top) == 37)
    }

    /// A shell: every layout pass of the keyboard's animation, up and back
    /// down, tapped repeatedly (the key bar's keyboard button): no resize.
    @Test func theKeyboardNeverResizesAShell() {
        var settle = TerminalResizeSettle()
        var page = Page(restingStackTop: resting, chromeTop: top, columns: 53, stackTop: resting)
        #expect(settle.measured(page.size(cell: cell)) == .wait)
        #expect(settle.settled() == Size(columns: 53, rows: 37))
        for _ in 0..<3 {
            for stackTop in Array(stride(from: resting, through: 340, by: -24)) + stride(from: 340, through: resting, by: 24) {
                page.stackTop = stackTop
                #expect(settle.measured(page.size(cell: cell)) == .nothing)
            }
        }
        #expect(settle.pending == nil)
        #expect(settle.settled() == nil)
    }

    /// A full-screen app: the keyboard's end (the stack's top in the layout
    /// pass the keyboard starts) is measured once; it settles into one resize
    /// to the rows above the keyboard, and closing it into one back.
    @Test func eachSettledKeyboardMoveResizesAFullScreenAppOnce() {
        var settle = TerminalResizeSettle()
        var page = Page(restingStackTop: resting, chromeTop: top, columns: 53, stackTop: resting, isTUI: true)
        #expect(settle.measured(page.size(cell: cell)) == .wait)
        #expect(settle.settled() == Size(columns: 53, rows: 37))
        for _ in 0..<3 {
            page.stackTop = 340
            #expect(settle.measured(page.size(cell: cell)) == .wait)
            #expect(settle.measured(page.size(cell: cell)) == .nothing)
            #expect(settle.settled() == Size(columns: 53, rows: 16))
            page.stackTop = resting
            #expect(settle.measured(page.size(cell: cell)) == .wait)
            #expect(settle.settled() == Size(columns: 53, rows: 37))
        }
    }

    /// Shown and hidden again before the settle: nothing reaches the app.
    @Test func aKeyboardTakenBackInsideTheSettleSendsNothing() {
        var settle = TerminalResizeSettle()
        var page = Page(restingStackTop: resting, chromeTop: top, columns: 53, stackTop: resting, isTUI: true)
        _ = settle.measured(page.size(cell: cell))
        _ = settle.settled()
        page.stackTop = 340
        #expect(settle.measured(page.size(cell: cell)) == .wait)
        page.stackTop = resting
        #expect(settle.measured(page.size(cell: cell)) == .nothing)
        #expect(settle.settled() == nil)
    }

    /// The rows follow the stack's top: a dock or inset change (the composer
    /// coming in, a tab's insets arriving) changes them.
    @Test func theRowsFollowTheStackTop() {
        #expect(sizing.rows(stackTop: 600, chromeTop: top) == 32)
        #expect(sizing.rows(stackTop: 810, chromeTop: top) == 45)
    }

    @Test func aRotationSendsExactlyOneDebouncedResize() {
        var settle = TerminalResizeSettle()
        let portrait = Page(restingStackTop: resting, chromeTop: top, columns: 53, stackTop: resting)
        _ = settle.measured(portrait.size(cell: cell))
        _ = settle.settled()
        // The rotation's layout passes: transient sizes, then the landscape
        // page held. Each measured change restarts the wait; nothing is sent.
        let passes = [
            Page(restingStackTop: 500, chromeTop: 40, columns: 80, stackTop: 500),
            Page(restingStackTop: 330, chromeTop: 24, columns: 104, stackTop: 330),
            Page(restingStackTop: 330, chromeTop: 24, columns: 104, stackTop: 330),
        ]
        var actions: [TerminalResizeSettle.Action] = []
        for pass in passes { actions.append(settle.measured(pass.size(cell: cell))) }
        #expect(actions == [.wait, .wait, .nothing])
        // The settle elapsed: one resize, the landscape grid.
        #expect(settle.settled() == Size(columns: 104, rows: 18))
        #expect(settle.settled() == nil)
        // The keyboard in landscape over a shell: still nothing.
        #expect(settle.measured(Page(restingStackTop: 330, chromeTop: 24, columns: 104, stackTop: 180).size(cell: cell)) == .nothing)
    }

    @Test func noLiftWhileTheGridFits() {
        #expect(TerminalGridSizing(cellHeight: 16).keyboardLift(gridRows: 37, visibleHeight: 37 * 16, cursorRow: 0) == 0)
    }

    /// While the app's redraw at the new rows is on its way, the page shows
    /// the grid it has, bottom-pinned and its top clipped: the prompt near
    /// the bottom (Claude Code, a shell) needs no lift.
    @Test func noLiftWhenTheCursorIsBelowTheClippedTop() {
        let sizing = TerminalGridSizing(cellHeight: 16)
        #expect(sizing.keyboardLift(gridRows: 37, visibleHeight: 20 * 16, cursorRow: 30) == 0)
        #expect(sizing.keyboardLift(gridRows: 37, visibleHeight: 20 * 16, cursorRow: 17) == 0)
    }

    @Test func aCursorUnderTheToolbarLiftsTheGridByWholeRows() {
        let sizing = TerminalGridSizing(cellHeight: 16)
        // vim on line 1 with the keyboard up, before its redraw: 17 rows clipped at the top.
        #expect(sizing.keyboardLift(gridRows: 37, visibleHeight: 20 * 16, cursorRow: 0) == CGFloat(17 * 16))
        #expect(sizing.keyboardLift(gridRows: 37, visibleHeight: 20 * 16, cursorRow: 10) == CGFloat(7 * 16))
        // Unknown cursor: the bottom rows stay above the keyboard.
        #expect(sizing.keyboardLift(gridRows: 37, visibleHeight: 20 * 16, cursorRow: nil) == 0)
    }
}

/// User report 2026-10-14: no resize for a size that only lasts a layout pass.
@Suite struct TerminalResizeSettleTests {
    typealias Size = TerminalResizeSettle.Size

    /// A page's first layout is inside its chrome's first pass (33 rows, then 36, then the page's 40).
    @Test func theFirstSizeSettlesLikeAnyOther() {
        var settle = TerminalResizeSettle()
        #expect(settle.measured(Size(columns: 53, rows: 33)) == .wait)
        #expect(settle.measured(Size(columns: 53, rows: 40)) == .wait)
        #expect(settle.settled() == Size(columns: 53, rows: 40))
        #expect(settle.applied == Size(columns: 53, rows: 40))
    }

    @Test func aSizeThatRevertsWithinTheSettleIsNeverSent() {
        var settle = TerminalResizeSettle()
        _ = settle.measured(Size(columns: 53, rows: 42))
        _ = settle.settled()
        // Mid-change: 39 rows for one pass, then 42 again (seen live).
        #expect(settle.measured(Size(columns: 53, rows: 39)) == .wait)
        #expect(settle.measured(Size(columns: 53, rows: 42)) == .nothing)
        #expect(settle.settled() == nil)
    }

    @Test func aSizeThatHoldsIsSentOnce() {
        var settle = TerminalResizeSettle()
        _ = settle.measured(Size(columns: 53, rows: 42))
        _ = settle.settled()
        #expect(settle.measured(Size(columns: 53, rows: 24)) == .wait)
        #expect(settle.measured(Size(columns: 53, rows: 24)) == .nothing)
        #expect(settle.settled() == Size(columns: 53, rows: 24))
        #expect(settle.settled() == nil)
        #expect(settle.measured(Size(columns: 53, rows: 24)) == .nothing)
    }
}
