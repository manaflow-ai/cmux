@testable import CmuxMobileTerminal
import XCTest

/// Leo 2026-11-29: "there's an extra row above and the thing clashes";
/// 2026-12-01: the phone shows the Mac's grid, scrolling line by line. The page
/// holds whole rows, so no row is cut under the bar and nothing paints over one.
final class TerminalWholeRowsTests: XCTestCase {
    // iPhone 17 Pro sim (the #70470 case): inset 119.3 pt, rows 16 pt.
    let viewport: CGFloat = 874
    let top: CGFloat = 119.3
    let row: CGFloat = 16

    func testTheLeftoverGoesAboveTheComposerNotUnderTheBar() {
        let bottom: CGFloat = 140
        let snapped = TerminalWholeRows.bottomInset(viewportHeight: viewport, topInset: top, bottomInset: bottom, rowHeight: row)
        let visible = viewport - top - snapped
        XCTAssertEqual(visible.truncatingRemainder(dividingBy: row), 0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(snapped, bottom)
        XCTAssertLessThan(snapped - bottom, row)
    }

    func testAtTheBottomOffsetRowZeroStartsOnTheTopInset() {
        // The regression: a document of 200 rows at rest left 11.3 pt of the
        // row above row 0 under the bar.
        let content = 200 * row
        let plain = TerminalDocumentLayout.bottomOffset(contentHeight: content, viewportHeight: viewport, topInset: top, bottomInset: 140)
        XCTAssertNotEqual((plain + top).truncatingRemainder(dividingBy: row), 0, accuracy: 0.5, "the old geometry cut a row")
        let bottom = TerminalWholeRows.bottomInset(viewportHeight: viewport, topInset: top, bottomInset: 140, rowHeight: row)
        let maxY = TerminalDocumentLayout.bottomOffset(contentHeight: content, viewportHeight: viewport, topInset: top, bottomInset: bottom)
        XCTAssertEqual((maxY + top).truncatingRemainder(dividingBy: row), 0, accuracy: 0.001)
    }

    func testKeyboardUpAndDownBothHoldWholeRows() {
        for bottom: CGFloat in [96, 140, 383.5, 421.7] {
            let snapped = TerminalWholeRows.bottomInset(viewportHeight: viewport, topInset: top, bottomInset: bottom, rowHeight: row)
            XCTAssertEqual((viewport - top - snapped).truncatingRemainder(dividingBy: row), 0, accuracy: 0.001, "bottom \(bottom)")
        }
    }

    func testAPageAlreadyWholeRowsIsUnchanged() {
        let bottom = viewport - top - 40 * row
        XCTAssertEqual(TerminalWholeRows.bottomInset(viewportHeight: viewport, topInset: top, bottomInset: bottom, rowHeight: row), bottom)
        XCTAssertEqual(TerminalWholeRows.bottomInset(viewportHeight: viewport, topInset: top, bottomInset: bottom + 0.004, rowHeight: row),
                       bottom + 0.004, "rounding noise is not a cut row")
    }

    func testNoRowsOrNoCellHeightLeavesTheInset() {
        XCTAssertEqual(TerminalWholeRows.bottomInset(viewportHeight: 100, topInset: 90, bottomInset: 5, rowHeight: row), 5)
        XCTAssertEqual(TerminalWholeRows.bottomInset(viewportHeight: viewport, topInset: top, bottomInset: 140, rowHeight: 0), 140)
    }

    func testAFlingComesToRestOnARowEdge() {
        let maxY: CGFloat = 2592
        let snapped = TerminalWholeRows.snappedOffset(1000.4, topInset: top, rowHeight: row, maxOffsetY: maxY)
        XCTAssertEqual((snapped + top).truncatingRemainder(dividingBy: row), 0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(abs(snapped - 1000.4), row / 2 + 0.001)
    }

    func testTheEndsStayReachable() {
        XCTAssertEqual(TerminalWholeRows.snappedOffset(2999.99, topInset: top, rowHeight: row, maxOffsetY: 3000), 3000)
        XCTAssertEqual(TerminalWholeRows.snappedOffset(5000, topInset: top, rowHeight: row, maxOffsetY: 3000), 3000)
        XCTAssertEqual(TerminalWholeRows.snappedOffset(-top, topInset: top, rowHeight: row, maxOffsetY: 3000), -top)
        XCTAssertEqual(TerminalWholeRows.snappedOffset(-500, topInset: top, rowHeight: row, maxOffsetY: 3000), -top)
    }

    func testAShortDocumentStaysPinnedToTheTop() {
        XCTAssertEqual(TerminalWholeRows.snappedOffset(4, topInset: top, rowHeight: row, maxOffsetY: -top), -top)
    }

    func testTheFlagIsOffByDefault() {
        XCTAssertFalse(UserDefaults.standard.bool(forKey: TerminalWholeRows.defaultsKey))
    }
}
