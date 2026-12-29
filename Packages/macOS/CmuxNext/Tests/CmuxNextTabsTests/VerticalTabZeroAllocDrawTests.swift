import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

/// Verifies ``VerticalTabListView`` renders normal, selected, tinted, dormant, unread, grouped,
/// and narrow/collapsed rows cleanly via CoreGraphics draw paths without trapping on small rects.
@MainActor @Suite struct VerticalTabZeroAllocDrawTests {
    @Test func drawsGroupedColoredDormantAndCollapsedRows() throws {
        let group = TabGroupItem(id: TabGroupID("g1"), name: "Docs", colorToken: .green)
        let first = TabItem(id: TabID("t1"), title: "Active Tab", icon: .icon(.search), isUnread: true)
        var dormant = TabItem(id: TabID("t2"), title: "Dormant Tab", icon: .icon(.search), status: .needsInput, tint: .blue)
        dormant.isDormant = true
        let third = TabItem(id: TabID("t3"), title: "Grouped Tab", icon: .none, groupID: group.id)
        let model = TabStripModel(tabs: [first, dormant, third], groups: [group], selectedID: first.id)

        let view = VerticalTabListView(model: model)
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 260)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)

        // Collapsed icon-only mode (narrow bars & pills).
        view.isCollapsed = true
        view.frame = NSRect(x: 0, y: 0, width: 44, height: 260)
        view.layoutSubtreeIfNeeded()
        let collapsedRep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: collapsedRep)
        #expect(collapsedRep.pixelsWide > 0 && collapsedRep.pixelsHigh > 0)
    }
}
