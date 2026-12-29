import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor
@Suite(.serialized)
struct TabStripRevealControllerCacheTests {
    @Test func applyPlusButtonModeCachesSteadyStateAndRecoversFromDrift() {
        let strip = TabStripView(model: TabStripModel())
        let controller = TabStripRevealController(strip: strip)

        controller.applyPlusButtonMode()
        #expect(controller.applyCount == 1)

        // Repeat applyPlusButtonMode with unchanged settings and aligned controls is a cache hit.
        controller.applyPlusButtonMode()
        #expect(controller.applyCount == 1)

        // External restAlpha drift invalidates the fast path and restores restAlpha.
        let expectedAlpha = controller.hover.restAlpha
        controller.hover.restAlpha = -1
        controller.applyPlusButtonMode()
        #expect(controller.applyCount == 2)
        #expect(controller.hover.restAlpha == expectedAlpha)

        // External HoverReveal membership drift invalidates the fast path and restores control alignment.
        if HoverReveal.owner(of: strip.newTabButton) != nil {
            controller.hover.remove(strip.newTabButton)
        } else {
            controller.hover.add(strip.newTabButton)
        }
        controller.applyPlusButtonMode()
        #expect(controller.applyCount == 3)

        // Subsequent repeat call hits cache again.
        controller.applyPlusButtonMode()
        #expect(controller.applyCount == 3)
    }
}
