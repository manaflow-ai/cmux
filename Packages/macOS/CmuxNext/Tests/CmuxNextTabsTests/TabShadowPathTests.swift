import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct TabShadowPathTests {
    @Test func liftedTabCellSetsAndUpdatesShadowPathWithBounds() throws {
        let item = TabItem(id: TabID("tab-1"), title: "Terminal")
        let cell = TabCell(item: item)
        cell.frame = CGRect(x: 0, y: 0, width: 160, height: 30)
        #expect(cell.backgroundLayer.shadowPath == nil)

        cell.isLifted = true
        let liftedPath = try #require(cell.backgroundLayer.shadowPath)
        #expect(liftedPath.boundingBoxOfPath == cell.backgroundLayer.bounds)

        cell.frame = CGRect(x: 0, y: 0, width: 120, height: 30)
        let resizedPath = try #require(cell.backgroundLayer.shadowPath)
        #expect(resizedPath.boundingBoxOfPath == cell.backgroundLayer.bounds)
        // The pill is the 120 pt slot less its inset on each side.
        #expect(resizedPath.boundingBoxOfPath.width == cell.metrics.pillFrame(slotWidth: 120, height: 30).width)
        #expect(resizedPath.boundingBoxOfPath.width < liftedPath.boundingBoxOfPath.width)
    }

    @Test func verticalTabListSetsUpdatesAndClearsShadowPathOnHoverExpand() throws {
        let tabs = [TabItem(id: TabID("v1"), title: "One"), TabItem(id: TabID("v2"), title: "Two")]
        let model = TabStripModel(tabs: tabs, groups: [], selectedID: tabs.first?.id)
        let view = VerticalTabListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        window.contentView = view
        view.isCollapsed = true
        view.expandsOnHover = true
        view.frame = NSRect(x: 0, y: 0, width: 48, height: 400)
        view.layoutSubtreeIfNeeded()
        #expect(view.layer?.shadowPath == nil)

        view.beginHoverExpansion()
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 400)
        view.layoutSubtreeIfNeeded()
        let expandedPath = try #require(view.layer?.shadowPath)
        #expect(expandedPath.boundingBoxOfPath == view.bounds)

        view.frame = NSRect(x: 0, y: 0, width: 220, height: 500)
        view.layoutSubtreeIfNeeded()
        let resizedPath = try #require(view.layer?.shadowPath)
        #expect(resizedPath.boundingBoxOfPath.height == 500)

        view.endHoverExpansion()
        #expect(view.layer?.shadowPath == nil)
    }
}
