@testable import CmuxMobileTerminal
import XCTest

/// Leo 2026-11-29: "there's an extra row above and the thing clashes". A shell
/// at rest left the bottom of the row above row 0 showing under the bar.
final class TerminalStatusScrimTests: XCTestCase {
    func testRestingCoversTheCutRowDownToTheFirstWholeRow() {
        // iPhone 17 Pro sim: inset 119.3 pt, rows 16 pt, the row at the inset 11.3 pt in.
        let shape = TerminalStatusScrim.shape(topInset: 119.3, contentYAtInset: 16 * 40 + 11.3, rowHeight: 16, resting: true)
        XCTAssertEqual(shape.height, 119.3 + 4.7, accuracy: 0.01)
        XCTAssertEqual(shape.locations, [0, 1, 1])
    }

    func testRestingOnARowBoundaryCoversOnlyTheInset() {
        let shape = TerminalStatusScrim.shape(topInset: 119.3, contentYAtInset: 16 * 40, rowHeight: 16, resting: true)
        XCTAssertEqual(shape.height, 119.3, accuracy: 0.01)
    }

    func testShortDocumentPinnedToTheTopCoversOnlyTheInset() {
        let shape = TerminalStatusScrim.shape(topInset: 119.3, contentYAtInset: 0, rowHeight: 16, resting: true)
        XCTAssertEqual(shape.height, 119.3, accuracy: 0.01)
    }

    func testScrolledKeepsTheFadeAtTheInset() {
        let shape = TerminalStatusScrim.shape(topInset: 120, contentYAtInset: 16 * 10 + 5, rowHeight: 16, resting: false)
        XCTAssertEqual(shape.height, 120)
        XCTAssertEqual(shape.locations[1], Double(102) / 120, accuracy: 1e-9)
    }

    /// Whole rows: no row is cut, so the scrim never reaches below the inset
    /// to paint over one (one way to keep the bar clean, not two).
    func testWholeRowsRestingStaysAtTheInset() {
        let shape = TerminalStatusScrim.shape(topInset: 119.3, contentYAtInset: 16 * 40 + 11.3, rowHeight: 16, resting: true,
                                              wholeRows: true)
        XCTAssertEqual(shape.height, 119.3, accuracy: 0.01)
        XCTAssertEqual(shape.locations, [0, 1, 1])
    }
}
