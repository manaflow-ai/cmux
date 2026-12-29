import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarItemAndEmptyRowFastPathTests {
    @Test func emptyGroupRowSkipsHoverWritesWithoutAddHandlerAndCachesLayout() {
        let row = EmptyGroupRowView(key: .emptyGroup(GroupID("g1")))
        row.frame = NSRect(x: 0, y: 0, width: 240, height: 28)
        row.configure(groupID: GroupID("g1"), groupName: "Inbox")
        row.layoutSubtreeIfNeeded()
        let initialKey = row.appliedLayoutKey
        #expect(initialKey != nil)
        #expect(row.addButton.isHidden)

        // Hover without onAdd leaves text/layout/display untouched.
        row.needsLayout = false
        row.needsDisplay = false
        row.isHovered = true
        #expect(!row.needsLayout)
        #expect(!row.needsDisplay)
        #expect(row.appliedLayoutKey == initialKey)

        // Adding onAdd updates visibility and invalidates cached layout.
        row.onAdd = {}
        #expect(!row.addButton.isHidden)
        #expect(row.appliedLayoutKey == nil)
        row.layoutSubtreeIfNeeded()
        let withAddKey = row.appliedLayoutKey
        #expect(withAddKey != nil)
        #expect(withAddKey != initialKey)

        // Steady-state layout keeps cached key.
        row.layout()
        #expect(row.appliedLayoutKey == withAddKey)
    }
}
