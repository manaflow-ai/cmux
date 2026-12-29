import AppKit
@testable import CmuxNextHomeEngine
import Testing

/// Verifies that ``HomeChiefCardButton/drawFocusRingMask()`` caches its rounded ``NSBezierPath`` across
/// repeated focus-ring draws and invalidates on resize.
@MainActor @Suite struct HomeChiefCardButtonFocusRingCacheTests {
    @Test func cachesFocusRingMaskPathAcrossRedrawsAndResizes() throws {
        let button = HomeChiefCardButton(cornerRadius: 8)
        button.frame = NSRect(x: 0, y: 0, width: 80, height: 26)
        let rep = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        button.drawFocusRingMask()
        let first = try #require(button.cachedFocusRingPath)
        button.drawFocusRingMask()
        let second = try #require(button.cachedFocusRingPath)
        #expect(second.path === first.path)

        button.frame = NSRect(x: 0, y: 0, width: 110, height: 26)
        button.drawFocusRingMask()
        let resized = try #require(button.cachedFocusRingPath)
        #expect(resized.path !== first.path)
        NSGraphicsContext.restoreGraphicsState()
    }
}
