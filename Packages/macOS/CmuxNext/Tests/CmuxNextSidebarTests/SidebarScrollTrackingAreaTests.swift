import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A scroll tick makes no tracking area again. The clip's move dirties the tracking areas of every view under it, so
/// AppKit calls `updateTrackingAreas` on the list and on every row's views each tick; the list and each row's pull
/// request badge removed their one `.inVisibleRect` area and added a new one every time (the area follows the view by
/// itself), and a new area under a still pointer has AppKit send its entered event again.
@MainActor @Suite struct SidebarScrollTrackingAreaTests {
    @Test func theListKeepsItsOneTrackingAreaAcrossUpdates() throws {
        let h = SidebarRowGeometryTests.make(60)
        defer { h.window.close() }
        h.list.updateTrackingAreas()
        let area = try #require(h.list.trackingAreas.first)
        #expect(h.list.trackingAreas.count == 1)
        #expect(area.options.contains([.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect]))
        for _ in 0..<5 { h.list.updateTrackingAreas() }
        #expect(h.list.trackingAreas.count == 1 && h.list.trackingAreas.first === area, "an update made the list's tracking area again")
        // An area someone else put on the list goes at the next update, as before; the list's own stays.
        h.list.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: h.list))
        h.list.updateTrackingAreas()
        #expect(h.list.trackingAreas.count == 1 && h.list.trackingAreas.first === area)
        // Taken away, it is made again.
        h.list.removeTrackingArea(area)
        h.list.updateTrackingAreas()
        #expect(h.list.trackingAreas.count == 1 && h.list.trackingAreas.first !== area)
    }

    @Test func aPullRequestBadgeKeepsItsOneTrackingAreaAcrossUpdates() throws {
        let badge = SidebarPullRequestBadgeView(frame: NSRect(x: 0, y: 0, width: 40, height: 16))
        badge.updateTrackingAreas()
        let area = try #require(badge.trackingAreas.first)
        for _ in 0..<5 { badge.updateTrackingAreas() }
        #expect(badge.trackingAreas.count == 1 && badge.trackingAreas.first === area, "an update made the badge's tracking area again")
    }
}
