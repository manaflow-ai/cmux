import CoreGraphics
import Testing
@testable import CmuxMobileTerminal

/// Leo, 2026-11-12: "the resizing is so wack when j tap the thijg";
/// 2026-11-15: "i meant previously there was the thing that stopped the
/// resizing when you closed the ios built in keyboard". The soft keyboard
/// insets the page; it never resizes the Mac's PTY. The geometry's cases are
/// Rust's (cmux-terminal-projection `keyboard_tests.rs`); these check the
/// settle and that the iOS binding carries each answer.
@Suite struct TerminalGridSizingTests {
    typealias Size = TerminalResizeSettle.Size

    /// The page's claimed rows at cell 16.4: the resting top (676, toolbar at
    /// 62) gives 37 whatever the keyboard does; landscape (330, 24) gives 18.
    @Test func showingAndClosingTheKeyboardSendsNoResize() {
        var settle = TerminalResizeSettle()
        #expect(settle.measured(Size(columns: 53, rows: 37)) == .sendNow(Size(columns: 53, rows: 37)))
        // Every layout pass of the keyboard's animation, up and back down,
        // tapped repeatedly (the key bar's keyboard button), TUI or shell: the
        // stack top moves, the claimed rows read the resting top.
        for _ in 0..<3 {
            for _ in 0..<26 { #expect(settle.measured(Size(columns: 53, rows: 37)) == .nothing) }
        }
        #expect(settle.pending == nil)
        #expect(settle.settled() == nil)
    }

    @Test func aRotationSendsExactlyOneDebouncedResize() {
        var settle = TerminalResizeSettle()
        _ = settle.measured(Size(columns: 53, rows: 37))
        // The rotation's layout passes: transient sizes, then the landscape
        // page held. Each measured change restarts the wait; nothing is sent.
        let passes = [Size(columns: 80, rows: 28), Size(columns: 104, rows: 18), Size(columns: 104, rows: 18)]
        var actions: [TerminalResizeSettle.Action] = []
        for pass in passes { actions.append(settle.measured(pass)) }
        #expect(actions == [.wait, .wait, .nothing])
        // The settle elapsed: one resize, the landscape grid.
        #expect(settle.settled() == Size(columns: 104, rows: 18))
        #expect(settle.settled() == nil)
        // The keyboard in landscape: still nothing.
        #expect(settle.measured(Size(columns: 104, rows: 18)) == .nothing)
    }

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
    #endif
}

/// User report 2026-10-14: no resize for a size that only lasts a layout pass.
@Suite struct TerminalResizeSettleTests {
    typealias Size = TerminalResizeSettle.Size

    @Test func theFirstSizeGoesAtOnce() {
        var settle = TerminalResizeSettle()
        #expect(settle.measured(Size(columns: 53, rows: 42)) == .sendNow(Size(columns: 53, rows: 42)))
    }

    @Test func aSizeThatRevertsWithinTheSettleIsNeverSent() {
        var settle = TerminalResizeSettle()
        _ = settle.measured(Size(columns: 53, rows: 42))
        // Mid-change: 39 rows for one pass, then 42 again (seen live).
        #expect(settle.measured(Size(columns: 53, rows: 39)) == .wait)
        #expect(settle.measured(Size(columns: 53, rows: 42)) == .nothing)
        #expect(settle.settled() == nil)
    }

    @Test func aSizeThatHoldsIsSentOnce() {
        var settle = TerminalResizeSettle()
        _ = settle.measured(Size(columns: 53, rows: 42))
        #expect(settle.measured(Size(columns: 53, rows: 24)) == .wait)
        #expect(settle.measured(Size(columns: 53, rows: 24)) == .nothing)
        #expect(settle.settled() == Size(columns: 53, rows: 24))
        #expect(settle.settled() == nil)
        #expect(settle.measured(Size(columns: 53, rows: 24)) == .nothing)
    }
}
