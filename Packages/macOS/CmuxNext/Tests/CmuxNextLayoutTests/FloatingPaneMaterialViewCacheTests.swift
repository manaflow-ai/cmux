import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor
struct FloatingPaneMaterialViewCacheTests {
    @Test func cachesMaskImageAcrossTogglesAndReappliesWhenCleared() {
        let regular = FloatingPaneCorners(uniform: 12)
        let expanded = FloatingPaneCorners(uniform: 16)

        let view = FloatingPaneMaterialView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        view.show(.popover, corners: regular)
        let firstMask = view.effectViewForTesting.maskImage
        #expect(firstMask != nil)
        #expect(view.maskApplyCount == 1)
        #expect(view.maskBuildCount == 1)

        // Repeated show with unchanged size and corners hits cache.
        view.show(.popover, corners: regular)
        #expect(view.maskApplyCount == 1)
        #expect(view.maskBuildCount == 1)

        // Clearing maskImage externally forces re-application from cache without rebuilding.
        view.effectViewForTesting.maskImage = nil
        view.show(.popover, corners: regular)
        #expect(view.maskApplyCount == 2)
        #expect(view.maskBuildCount == 1)
        #expect(view.effectViewForTesting.maskImage === firstMask)

        // Switching corners builds once, and switching back hits the per-instance cache.
        view.show(.popover, corners: expanded)
        #expect(view.maskApplyCount == 3)
        #expect(view.maskBuildCount == 2)

        view.show(.popover, corners: regular)
        #expect(view.maskApplyCount == 4)
        #expect(view.maskBuildCount == 2)
        #expect(view.effectViewForTesting.maskImage === firstMask)
    }
}
