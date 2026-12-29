import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import Testing

@MainActor
struct PageHostGlassLayerCacheTests {
    @Test func skipsRedundantSurfaceReconciliationWhenReportUnchanged() {
        let layer = PageHostGlassLayer(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let surfaceA = PageHostGlassSurface(
            id: "g1",
            level: .popover,
            rect: CGRect(x: 20, y: 20, width: 200, height: 120),
            radius: 10,
            opacity: 1
        )
        let surfaceB = PageHostGlassSurface(
            id: "g1",
            level: .popover,
            rect: CGRect(x: 40, y: 20, width: 200, height: 120),
            radius: 10,
            opacity: 1
        )

        layer.apply([surfaceA], paneZoom: 1)
        #expect(layer.applyCount == 1)
        #expect(layer.views.count == 1)

        layer.apply([surfaceA], paneZoom: 1)
        #expect(layer.applyCount == 1)

        layer.apply([surfaceA], paneZoom: 1.5)
        #expect(layer.applyCount == 2)

        layer.apply([surfaceB], paneZoom: 1.5)
        #expect(layer.applyCount == 3)

        layer.apply([], paneZoom: 1.5)
        #expect(layer.applyCount == 4)
        #expect(layer.views.isEmpty)
    }
}
