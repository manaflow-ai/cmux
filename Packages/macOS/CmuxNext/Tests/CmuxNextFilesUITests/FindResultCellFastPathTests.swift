import AppKit
@testable import CmuxNextFilesUI
import Testing

@MainActor
@Suite struct FindResultCellFastPathTests {
    @Test func findResultCellCachesDisplayedMatchAcrossRepeatShowCalls() {
        _ = NSApplication.shared
        let cell = FindResultCell(identifier: NSUserInterfaceItemIdentifier("find-result"))
        let match = RipgrepMatch(
            path: "/tmp/App.swift",
            relativePath: "Sources/App.swift",
            line: 42,
            column: 9,
            preview: "let value = 1"
        )

        cell.show(match)
        let firstApplied = cell.appliedMatch
        #expect(firstApplied == FindResultCell.DisplayedMatch(relativePath: "Sources/App.swift", line: 42, preview: "let value = 1"))
        #expect(cell.textField?.stringValue == "let value = 1")
        #expect(cell.accessibilityLabel() == "Sources/App.swift:42 let value = 1")

        // Repeat show with same visible match keeps cached key and text.
        cell.show(match)
        #expect(cell.appliedMatch == firstApplied)

        // Different line updates cell and cached match cleanly.
        let updated = RipgrepMatch(
            path: "/tmp/App.swift",
            relativePath: "Sources/App.swift",
            line: 99,
            column: 3,
            preview: "let value = 2"
        )
        cell.show(updated)
        #expect(cell.appliedMatch != firstApplied)
        #expect(cell.textField?.stringValue == "let value = 2")
        #expect(cell.accessibilityLabel() == "Sources/App.swift:99 let value = 2")
    }
}
