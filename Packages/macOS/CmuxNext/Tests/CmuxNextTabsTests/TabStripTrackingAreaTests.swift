import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor
struct TabStripTrackingAreaTests {
    @Test func tabStripAndPlaygroundControlKeepTheirVisibleRectTrackingAreas() throws {
        _ = NSApplication.shared
        let model = TabStripModel(tabs: [], selectedID: nil)
        let strip = TabStripView(model: model)
        strip.frame = NSRect(x: 0, y: 0, width: 300, height: 32)
        strip.updateTrackingAreas()
        let area = try #require(strip.trackingArea)
        #expect(area.options == [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect])

        for step in 1...5 {
            strip.frame = NSRect(x: 0, y: 0, width: 300 + CGFloat(step * 10), height: 32)
            strip.updateTrackingAreas()
            #expect(strip.trackingArea === area)
            #expect(strip.trackingAreas.filter { $0.owner === strip }.count == 1)
        }

        strip.removeTrackingArea(area)
        strip.updateTrackingAreas()
        #expect(strip.trackingArea != nil && strip.trackingArea !== area)

        let hoverControl = TabBarPlaygroundNewTabControl(style: .chevronOnHover, model: model)
        hoverControl.frame = NSRect(x: 0, y: 0, width: 44, height: 24)
        hoverControl.updateTrackingAreas()
        let controlArea = try #require(hoverControl.trackingAreas.first { $0.owner === hoverControl })
        #expect(controlArea.options.contains(.inVisibleRect))
        for step in 1...4 {
            hoverControl.frame = NSRect(x: 0, y: 0, width: 44 + CGFloat(step * 4), height: 24)
            hoverControl.updateTrackingAreas()
        }
        let after = hoverControl.trackingAreas.filter { $0.owner === hoverControl }
        #expect(after.count == 1 && after.first === controlArea)

        let plainControl = TabBarPlaygroundNewTabControl(style: .plusOnly, model: model)
        plainControl.updateTrackingAreas()
        #expect(plainControl.trackingAreas.filter { $0.owner === plainControl }.isEmpty)
    }
}
