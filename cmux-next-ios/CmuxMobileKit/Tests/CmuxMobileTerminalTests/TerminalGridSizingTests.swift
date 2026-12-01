import CoreGraphics
import Testing
@testable import CmuxMobileTerminal

/// Leo, 2026-11-12: "the resizing is so wack when j tap the thijg";
/// 2026-11-15: "i meant previously there was the thing that stopped the
/// resizing when you closed the ios built in keyboard". The soft keyboard
/// insets the page; it never resizes the Mac's PTY. The cases are Rust's
/// (cmux-terminal-projection `keyboard_tests.rs`, `resize_tests.rs`); these
/// check that the iOS binding carries each answer.
@Suite struct TerminalGridSizingTests {
    #if os(iOS)
    /// The Swift wrapper passes every field through the Rust rules.
    @Test func theBindingCarriesTheRules() {
        typealias Placement = TerminalGridSizing.KeyboardPlacement
        #expect(TerminalGridSizing.defaultHeaderRows == 3)
        #expect(TerminalGridSizing(cellHeight: 16.4).rows(restingStackTop: 676, chromeTop: 62) == 37)
        #expect(TerminalGridSizing(cellHeight: 16.4).rows(restingStackTop: 500, chromeTop: 40) == 28)
        let sizing = TerminalGridSizing(cellHeight: 16)
        #expect(sizing.keyboardLift(gridRows: 37, visibleHeight: 20 * 16, cursorRow: 10) == 7 * 16)
        #expect(sizing.keyboardLift(gridRows: 37, visibleHeight: 20 * 16, cursorRow: nil) == 0)
        #expect(sizing.keyboardPlacement(gridRows: 37, visibleHeight: 20.5 * 16, cursorRow: 36)
                == Placement(lift: 0, headerRows: 3, headerCover: 8))
        #expect(sizing.keyboardPlacement(gridRows: 12, visibleHeight: 25 * 16, cursorRow: 5, areaRows: 45)
                == Placement(lift: 20 * 16, headerRows: 0))
        #expect(TerminalGridSizing(cellHeight: 16, headerRows: 1)
                    .keyboardPlacement(gridRows: 37, visibleHeight: 20 * 16, cursorRow: 10)
                == Placement(lift: 8 * 16, headerRows: 1))
    }

    /// A rotation: the first size at once, then one debounced resize.
    @Test func theBindingCarriesTheSettle() {
        typealias Size = TerminalResizeSettle.Size
        #expect(TerminalResizeSettle.settle == .milliseconds(250))
        var settle = TerminalResizeSettle()
        #expect(settle.measured(Size(columns: 53, rows: 37)) == .sendNow(Size(columns: 53, rows: 37)))
        #expect(settle.measured(Size(columns: 53, rows: 37)) == .nothing)
        #expect(settle.measured(Size(columns: 80, rows: 28)) == .wait)
        #expect(settle.measured(Size(columns: 104, rows: 18)) == .wait)
        #expect(settle.measured(Size(columns: 104, rows: 18)) == .nothing)
        #expect(settle.pending == Size(columns: 104, rows: 18))
        #expect(settle.settled() == Size(columns: 104, rows: 18))
        #expect(settle.applied == Size(columns: 104, rows: 18))
        #expect(settle.settled() == nil)
    }

    /// M-BLACK: the old grid stays on the composer until the Mac's new one is in.
    @Test func theBindingCarriesTheGridHold() {
        var hold = TerminalTUIGridHold()
        #expect(TerminalTUIGridHold.cap == .milliseconds(250 + 1500))
        hold.rowsChanged(from: 40, to: 25, shownRows: 40)
        hold.rowsChanged(from: 25, to: 30, shownRows: 40)
        #expect(hold.rows(page: 30) == 40)
        hold.replayed(rows: 25, page: 30, claimPending: true)
        #expect(hold.rows(page: 30) == 25)
        hold.replayed(rows: 30, page: 30, claimPending: false)
        #expect(hold.heldRows == nil)
        hold.rowsChanged(from: 40, to: 25, shownRows: 50)
        #expect(hold.heldRows == nil)
    }
    #endif
}
