import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct ThemedPopUpButtonCellCacheTests {
    @Test func chevronImageCachesPerPullsDownSizeAndInkAndCellCopyStaysSafe() throws {
        let button = ThemedPopUpButton(frame: .zero, pullsDown: false)
        let first = try #require(button.chevronImage(pullsDown: false, ink: .systemBlue, pointSize: 9.1))
        let second = try #require(button.chevronImage(pullsDown: false, ink: .systemBlue, pointSize: 9.1))
        #expect(first === second)

        // Changing ink invalidates cached chevron.
        let differentInk = try #require(button.chevronImage(pullsDown: false, ink: .systemRed, pointSize: 9.1))
        #expect(differentInk !== first)

        // Changing pullsDown invalidates cached chevron.
        let pullDown = try #require(button.chevronImage(pullsDown: true, ink: .systemRed, pointSize: 9.1))
        #expect(pullDown !== differentInk)

        // Copying the NSCell must remain safe (no cached ref properties on NSCell).
        let copied = try #require(button.cell?.copy() as? ThemedPopUpButtonCell)
        #expect(copied !== button.cell)
    }
}
