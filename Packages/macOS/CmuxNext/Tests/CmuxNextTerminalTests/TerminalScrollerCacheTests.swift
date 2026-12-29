import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor
struct TerminalScrollerCacheTests {
    @Test func skipsRedundantDocumentLayoutWhenScrollbarAndViewportUnchanged() {
        let scroller = TerminalScroller()
        scroller.frame = NSRect(x: 0, y: 0, width: 16, height: 300)
        scroller.layoutSubtreeIfNeeded()

        let barA = TerminalScrollbar(totalRows: 200, offsetRows: 50, visibleRows: 40)
        let barB = TerminalScrollbar(totalRows: 200, offsetRows: 60, visibleRows: 40)

        scroller.update(barA)
        let afterA = scroller.documentLayoutCount
        #expect(afterA >= 1)

        scroller.update(barA)
        scroller.layout()
        #expect(scroller.documentLayoutCount == afterA)

        scroller.update(barB)
        #expect(scroller.documentLayoutCount == afterA + 1)

        scroller.update(barB)
        #expect(scroller.documentLayoutCount == afterA + 1)

        scroller.frame = NSRect(x: 0, y: 0, width: 16, height: 420)
        scroller.layoutSubtreeIfNeeded()
        scroller.layout()
        #expect(scroller.documentLayoutCount == afterA + 2)
    }
}
