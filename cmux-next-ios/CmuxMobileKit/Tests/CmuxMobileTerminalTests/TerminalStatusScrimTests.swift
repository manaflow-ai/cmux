@testable import CmuxMobileTerminal
import XCTest

/// Leo 2026-11-29: "there's an extra row above and the thing clashes". The
/// scrim's fade ended at the top inset, inside the 8 pt gap under the bar, so
/// the row above row 0 showed through it at rest.
final class TerminalStatusScrimTests: XCTestCase {
    func testScrimIsSolidDownToTheTopInset() {
        // Colors are [solid, solid, clear]: the second stop at 1 keeps every
        // point above the inset solid; nothing above row 0 shows.
        XCTAssertEqual(TerminalStatusScrim.locations, [0, 1, 1])
    }
}
