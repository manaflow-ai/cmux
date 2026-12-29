import AppKit
@testable import CmuxNextFloating
import Testing

@MainActor
struct NightSkyViewCacheTests {
    @Test func skipsRedundantRebuildsAndBackingScaleUpdates() {
        let view = NightSkyView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.layout()
        #expect(view.rebuildApplyCount == 1)

        view.layout()
        #expect(view.rebuildApplyCount == 1)

        view.loops = false
        #expect(view.rebuildApplyCount == 2)

        view.layout()
        #expect(view.rebuildApplyCount == 2)

        view.viewDidChangeBackingProperties()
        #expect(view.backingScaleApplyCount == 1)

        view.viewDidChangeBackingProperties()
        #expect(view.backingScaleApplyCount == 1)

        view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        view.layout()
        #expect(view.rebuildApplyCount == 3)
    }
}
