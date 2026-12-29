import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import QuartzCore
import Testing

@MainActor @Suite struct TitleFadeAndTooltipFastPathTests {
    @Test func titleFadeCachesMaskLocationsAcrossUnchangedApplyPasses() throws {
        let textLayer = CALayer()
        let fade = TitleFade(textLayer: textLayer, gate: Motion.tabs)
        let clipped = TitleFadeGeometry(textWidth: 320, span: 120, visibleWidth: 120,
                                        leadingPadding: 4, trailingPadding: 0, fadeWidth: 20)
        let frame = CGRect(x: 4, y: 0, width: 120, height: 18)

        fade.apply(clipped, frame: frame, animated: false)
        let firstMask = try #require(textLayer.mask as? CAGradientLayer)
        let firstLocations = try #require(fade.appliedMaskLocations)
        #expect(firstLocations == clipped.maskLocations)

        // Repeating apply with identical geometry keeps the same mask and cached locations.
        fade.apply(clipped, frame: frame, animated: false)
        #expect(textLayer.mask === firstMask)
        #expect(fade.appliedMaskLocations == firstLocations)

        // Unclipping clears mask and cached locations cleanly.
        let unclipped = TitleFadeGeometry(textWidth: 80, span: 120, visibleWidth: 120,
                                          leadingPadding: 4, trailingPadding: 0, fadeWidth: 20)
        fade.apply(unclipped, frame: frame, animated: false)
        #expect(textLayer.mask == nil)
        #expect(fade.appliedMaskLocations == nil)
    }

    @Test func tooltipContentViewCachesTextAndKeycapMeasurementsAndLayoutKey() throws {
        let view = TooltipContentView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        view.set(text: "Open Command Palette", shortcut: "⌘K")
        let size1 = view.fittingSurfaceSize()
        let textCache1 = try #require(view.cachedTextSize)
        let keycapCache1 = try #require(view.cachedKeycapSize)
        #expect(view.fittingSurfaceSize() == size1)
        #expect(view.cachedTextSize?.key == textCache1.key)
        #expect(view.cachedKeycapSize?.key == keycapCache1.key)

        view.layout()
        let layoutKey1 = try #require(view.cachedLayoutKey)
        view.layout()
        #expect(view.cachedLayoutKey == layoutKey1)

        // Identical set() is a no-op and preserves caches.
        view.set(text: "Open Command Palette", shortcut: "⌘K")
        #expect(view.cachedTextSize?.key == textCache1.key)
        #expect(view.cachedLayoutKey == layoutKey1)

        // Changing text invalidates text size and layout caches while keeping keycap cache.
        view.set(text: "Close Current Tab", shortcut: "⌘K")
        #expect(view.cachedTextSize == nil)
        #expect(view.cachedLayoutKey == nil)
        #expect(view.cachedKeycapSize?.key == keycapCache1.key)
    }
}
