import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor
struct TabEdgeFadeGeometryCacheTests {
    @Test func updateCachesMaskGeometryKeyAcrossRepeatedFrames() throws {
        let tabs = (0..<12).map { TabItem(id: TabID("t\($0)"), title: "Tab \($0)") }
        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: tabs.first?.id))
        strip.frame = NSRect(x: 0, y: 0, width: 320, height: 36)
        strip.layoutSubtreeIfNeeded()

        let fade = TabEdgeFade(strip: strip)
        fade.update()
        let firstKey = try #require(fade.appliedMaskGeometry)
        let firstLocations = fade.mask.locations

        // Repeated steady-state frame keeps cached geometry key and locations intact.
        fade.update()
        #expect(fade.appliedMaskGeometry == firstKey)
        #expect(fade.mask.locations == firstLocations)

        // Resizing the strip updates the cached geometry key.
        strip.frame = NSRect(x: 0, y: 0, width: 480, height: 36)
        strip.layoutSubtreeIfNeeded()
        fade.update()
        #expect(fade.appliedMaskGeometry != firstKey)
    }
}
