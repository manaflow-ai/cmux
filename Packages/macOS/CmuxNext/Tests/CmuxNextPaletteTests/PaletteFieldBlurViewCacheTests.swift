import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
@Suite
struct PaletteFieldBlurViewCacheTests {
    @Test func layoutCachesUnchangedBoundsAndRefreshesOnResize() {
        let blur = PaletteFieldBlurView(frame: NSRect(x: 0, y: 0, width: 520, height: 60))
        blur.layout()
        #expect(blur.layoutApplyCount == 1)

        blur.layout()
        blur.layout()
        #expect(blur.layoutApplyCount == 1)

        blur.frame = NSRect(x: 0, y: 0, width: 640, height: 60)
        blur.layout()
        #expect(blur.layoutApplyCount == 2)
    }
}
