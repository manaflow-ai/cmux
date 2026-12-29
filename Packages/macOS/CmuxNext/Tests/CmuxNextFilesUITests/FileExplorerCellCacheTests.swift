import AppKit
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
@Suite
struct FileExplorerCellCacheTests {
    private final class DummyDelegate: NSObject, NSTextFieldDelegate {}

    @Test func showSkipsIdenticalRowsAndRevertsLiveRenameEdit() {
        let cell = FileExplorerCell(identifier: NSUserInterfaceItemIdentifier("row"))
        let row = FileExplorerRow(
            url: URL(fileURLWithPath: "/tmp/App.swift"),
            name: "App.swift",
            depth: 1,
            isFolder: false,
            isExpanded: false,
            git: .modified
        )

        cell.show(row)
        #expect(cell.showApplyCount == 1)

        cell.show(row)
        cell.show(row)
        #expect(cell.showApplyCount == 1)

        let delegate = DummyDelegate()
        cell.beginEditing(delegate: delegate)
        cell.textField?.stringValue = "Unsaved.swift"
        cell.show(row)
        #expect(cell.textField?.isEditable == false)
        #expect(cell.textField?.stringValue == "App.swift")
        #expect(cell.showApplyCount == 2)

        let updated = FileExplorerRow(
            url: row.url,
            name: row.name,
            depth: row.depth,
            isFolder: row.isFolder,
            isExpanded: row.isExpanded,
            git: .added
        )
        cell.show(updated)
        #expect(cell.showApplyCount == 3)
    }
}
