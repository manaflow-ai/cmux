import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct ThemedTableRowSelectionPathCacheTests {
    @Test func reusesRoundedSelectionCGPathUntilGeometryChanges() {
        let row = ThemedTableRowView(frame: NSRect(x: 0, y: 0, width: 280, height: 28))
        let rect = CGRect(x: 4, y: 1, width: 272, height: 26)
        let first = row.selectionPath(for: rect, radius: 6)
        let second = row.selectionPath(for: rect, radius: 6)
        #expect(first === second)

        let resized = CGRect(x: 4, y: 1, width: 320, height: 26)
        let third = row.selectionPath(for: resized, radius: 6)
        #expect(third !== first)
    }
}
