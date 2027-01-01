import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarHeaderFastPathTests {
    @Test func folderHeaderDeduplicatesConfigureAndLayoutWithoutSpuriousDisplay() {
        let row = FolderHeaderRowView(key: .folder(.pinned, "src/ui"))
        row.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        row.configure(folder: "src/ui")
        row.layoutSubtreeIfNeeded()
        let firstKey = row.appliedLayoutKey
        #expect(firstKey != nil)

        row.needsDisplay = false
        row.needsLayout = false
        row.configure(folder: "src/ui")
        #expect(!row.needsLayout)
        #expect(!row.needsDisplay)

        row.layout()
        #expect(row.appliedLayoutKey == firstKey)
        #expect(!row.needsDisplay)

        row.configure(folder: "src/core")
        #expect(row.needsLayout)
        #expect(row.needsDisplay)
        row.layoutSubtreeIfNeeded()
        #expect(row.appliedLayoutKey != firstKey)
    }

    @Test func listHeaderDeduplicatesConfigureAndInvalidatesOnShareToggle() {
        let row = ListHeaderRowView(key: .listHeader(.projects))
        row.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        row.configure(.projects, count: 3, sharesLocalScreen: true, sharing: false)
        row.layoutSubtreeIfNeeded()
        let initialKey = row.appliedLayoutKey
        #expect(initialKey != nil)
        #expect(row.screenButton.isHidden)

        row.needsDisplay = false
        row.needsLayout = false
        row.configure(.projects, count: 3, sharesLocalScreen: true, sharing: false)
        #expect(!row.needsLayout)
        #expect(!row.needsDisplay)

        row.layout()
        #expect(row.appliedLayoutKey == initialKey)
        #expect(!row.needsDisplay)

        row.allowsShare = false
        #expect(row.appliedLayoutKey == nil)
        row.configure(.projects, count: 3, sharesLocalScreen: true, sharing: false)
        #expect(row.allowsShare)
        row.layoutSubtreeIfNeeded()
        #expect(row.appliedLayoutKey == initialKey)
    }
}
