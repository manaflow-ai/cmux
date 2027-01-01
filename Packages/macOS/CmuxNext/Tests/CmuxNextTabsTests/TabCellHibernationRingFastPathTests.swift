import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import QuartzCore
import Testing

@MainActor
@Suite(.serialized)
struct TabCellHibernationRingFastPathTests {
    @Test func layoutHibernationRingReusesCGPathWhenSizeIsUnchanged() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        var item = TabItem(id: TabID("hib-fast"), title: "Hibernated")
        item.isDormant = true
        let cell = TabCell(item: item)
        cell.frame = CGRect(x: 0, y: 0, width: 200, height: 32)

        let ring = try #require(cell.hibernationRingLayer)
        let firstPath = try #require(ring.path)

        // Translating the icon without changing its size reuses the cached CGPath.
        cell.layoutHibernationRing(iconFrame: CGRect(x: 24, y: 8, width: 16, height: 16), visible: true)
        let afterMove = try #require(ring.path)
        cell.layoutHibernationRing(iconFrame: CGRect(x: 42, y: 8, width: 16, height: 16), visible: true)
        let afterSecondMove = try #require(ring.path)
        #expect(ObjectIdentifier(afterMove) == ObjectIdentifier(afterSecondMove))
        #expect(ring.frame == CGRect(x: 40, y: 6, width: 20, height: 20))

        // Changing the icon size rebuilds the CGPath for the new ring bounds.
        cell.layoutHibernationRing(iconFrame: CGRect(x: 42, y: 8, width: 20, height: 20), visible: true)
        let afterResize = try #require(ring.path)
        #expect(ObjectIdentifier(afterResize) != ObjectIdentifier(afterSecondMove))
        #expect(ObjectIdentifier(firstPath) != ObjectIdentifier(afterResize))
    }
}
