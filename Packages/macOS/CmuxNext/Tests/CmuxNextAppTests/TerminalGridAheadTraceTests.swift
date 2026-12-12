#if DEBUG || CMUX_BENCH_HOOKS
@testable import CmuxNextTerminal
import CmuxNextTerminalGeometry
import Foundation
import Testing

/// `debug.motion`'s count of what no wait covers since a resize waits for no program: a frame of a new size that shows
/// while that size's own grid still waits for its display refresh, so the size shows before its PTY has the grid
/// (``TerminalGridAheadTrace``). The trace's two values come from it: the presents, and the longest span to the next
/// grid that goes.
@Suite struct TerminalGridAheadTraceTests {
    let narrow = CGSize(width: 400, height: 300)
    let wide = CGSize(width: 480, height: 300)
    let grid40 = TerminalGridSize(columns: 40, rows: 20)
    let grid48 = TerminalGridSize(columns: 48, rows: 20)

    /// A frame of a size whose own grid waits counts once per present; its span ends with the next grid that goes.
    @Test func aSizeShownWhileItsOwnGridWaitsCountsUntilAGridGoes() {
        var trace = TerminalGridAheadTrace()
        trace.asked(wide, grid: grid48)
        trace.showed(wide, waiting: grid48)
        #expect(trace.presents == 1)
        trace.sent()
        let span = trace.longestMs
        #expect(span >= 0)
        // The span ended: it does not grow, and a grid that goes with nothing shown ahead changes nothing.
        trace.sent()
        #expect(trace.longestMs == span)
        #expect(trace.presents == 1)
    }

    /// Not counted: a frame whose PTY has its grid (nothing waits), a frame whose size's grid went earlier while the
    /// next size's grid waits (a key spring asks each size a refresh ahead), and a frame of a size never asked.
    @Test func aSizeWhoseGridWentIsNotCounted() {
        var trace = TerminalGridAheadTrace()
        trace.asked(narrow, grid: grid40)
        trace.asked(wide, grid: grid48)
        trace.showed(narrow, waiting: nil)
        trace.showed(narrow, waiting: grid48)
        trace.showed(CGSize(width: 10, height: 10), waiting: grid48)
        trace.showed(nil, waiting: grid48)
        trace.asked(wide, grid: nil)
        #expect(trace.presents == 0)
        #expect(trace.longestMs == 0)
    }

    /// A size asked again fits its newest grid, and only the 8 newest sizes are kept.
    @Test func aSizeKeepsItsNewestGridAndOldSizesGo() {
        var trace = TerminalGridAheadTrace()
        trace.asked(wide, grid: grid40)
        trace.asked(wide, grid: grid48)
        trace.showed(wide, waiting: grid40)
        #expect(trace.presents == 0)
        trace.showed(wide, waiting: grid48)
        #expect(trace.presents == 1)
        for step in 1...8 { trace.asked(CGSize(width: 500 + step, height: 300), grid: grid40) }
        trace.showed(wide, waiting: grid48)
        #expect(trace.presents == 1)
    }

    /// A grid dropped with its view's hide ends the span without a time: nothing shows ahead of a grid that goes nowhere.
    @Test func aDroppedGridEndsTheSpanWithoutATime() {
        var trace = TerminalGridAheadTrace()
        trace.asked(wide, grid: grid48)
        trace.showed(wide, waiting: grid48)
        trace.dropped()
        #expect(trace.presents == 1)
        #expect(trace.longestMs == 0)
    }
}
#endif
