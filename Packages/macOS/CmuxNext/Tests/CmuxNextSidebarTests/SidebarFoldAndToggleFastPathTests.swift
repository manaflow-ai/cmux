import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarFoldAndToggleFastPathTests {
    private static func makeRow(key: SidebarRowKey, childCount: Int, isCollapsed: Bool) -> SidebarRow {
        SidebarRow(
            key: key,
            y: 0,
            height: 24,
            section: .pinned,
            group: nil,
            siblingIndex: 0,
            parentIndex: nil,
            isLastInGroup: false,
            isCollapsed: isCollapsed,
            childCount: childCount,
            groupColor: nil
        )
    }

    @Test func doneFoldRowDeduplicatesConfigureAndCachesLayout() {
        let key = SidebarRowKey.showMore(.projects)
        let row = SidebarDoneFoldRowView(key: key)
        row.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        let model = Self.makeRow(key: key, childCount: 5, isCollapsed: true)
        row.configure(model)
        row.layoutSubtreeIfNeeded()
        let firstKey = row.appliedLayoutKey
        #expect(firstKey != nil)

        row.needsLayout = false
        row.needsDisplay = false
        row.configure(model)
        #expect(!row.needsLayout)
        #expect(!row.needsDisplay)

        row.layout()
        #expect(row.appliedLayoutKey == firstKey)
        #expect(!row.needsDisplay)

        let expanded = Self.makeRow(key: key, childCount: 5, isCollapsed: false)
        row.configure(expanded)
        #expect(row.needsLayout)
        #expect(row.needsDisplay)
        row.layoutSubtreeIfNeeded()
        #expect(row.appliedLayoutKey != firstKey)
    }

    @Test func statusHeaderRowDeduplicatesConfigureAndCachesLayout() {
        let key = SidebarRowKey.status(.working)
        let row = StatusHeaderRowView(key: key)
        row.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        let model = Self.makeRow(key: key, childCount: 2, isCollapsed: false)
        row.configure(model)
        row.layoutSubtreeIfNeeded()
        let firstKey = row.appliedLayoutKey
        #expect(firstKey != nil)

        row.needsLayout = false
        row.needsDisplay = false
        row.configure(model)
        #expect(!row.needsLayout)
        #expect(!row.needsDisplay)

        row.layout()
        #expect(row.appliedLayoutKey == firstKey)
        #expect(!row.needsDisplay)

        let updated = Self.makeRow(key: key, childCount: 3, isCollapsed: false)
        row.configure(updated)
        #expect(row.needsLayout)
        row.layoutSubtreeIfNeeded()
        #expect(row.appliedLayoutKey != firstKey)
    }

    @Test func updateToggleDeduplicatesConfigureAndCachesLayout() {
        let toggle = SidebarUpdateToggle(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        toggle.fixedLook = .switchControl
        toggle.configure(title: "Automatic Updates", isOn: true, animated: false)
        toggle.layoutSubtreeIfNeeded()
        let firstKey = toggle.appliedLayoutKey
        #expect(firstKey != nil)

        toggle.needsLayout = false
        toggle.needsDisplay = false
        toggle.configure(title: "Automatic Updates", isOn: true, animated: false)
        #expect(!toggle.needsLayout)
        #expect(!toggle.needsDisplay)

        toggle.layout()
        #expect(toggle.appliedLayoutKey == firstKey)

        toggle.configure(title: "Automatic Updates", isOn: false, animated: false)
        #expect(toggle.needsLayout)
        toggle.layoutSubtreeIfNeeded()
        #expect(toggle.appliedLayoutKey != firstKey)
    }
}
