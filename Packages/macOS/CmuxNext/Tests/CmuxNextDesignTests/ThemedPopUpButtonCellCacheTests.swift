import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct ThemedPopUpButtonCellCacheTests {
    @Test func chevronImageCachesPerPullsDownSizeAndInk() throws {
        let cell = ThemedPopUpButtonCell(textCell: "Item", pullsDown: false)
        let first = try #require(cell.chevronImage(for: .systemBlue, pointSize: 9.1))
        let second = try #require(cell.chevronImage(for: .systemBlue, pointSize: 9.1))
        #expect(first === second)

        // Changing ink invalidates cached chevron.
        let differentInk = try #require(cell.chevronImage(for: .systemRed, pointSize: 9.1))
        #expect(differentInk !== first)

        // Changing pullsDown invalidates cached chevron.
        cell.pullsDown = true
        let pullDown = try #require(cell.chevronImage(for: .systemRed, pointSize: 9.1))
        #expect(pullDown !== differentInk)
    }
}
