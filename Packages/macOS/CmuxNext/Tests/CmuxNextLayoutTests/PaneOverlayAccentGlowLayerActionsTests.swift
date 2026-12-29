import AppKit
import CmuxNextDesign
import QuartzCore
import Testing
@testable import CmuxNextLayout

@MainActor
@Suite("PaneOverlayView accentGlow implicit actions")
struct PaneOverlayAccentGlowLayerActionsTests {
    @Test func accentGlowAndMaskDisableNonOpacityImplicitActionsAndPreserveOpacity() throws {
        let overlay = PaneOverlayView(frame: NSRect(x: 0, y: 0, width: 320, height: 220))
        let blue = ThemeRGB(oklchLightness: 0.6, chroma: 0.15, hue: 240)
        overlay.accentGlow = ThemeFlourishes.Glow(dark: blue, light: blue, radius: 12, opacity: 0.4)
        overlay.layoutAccentGlow(rect: NSRect(x: 4, y: 4, width: 312, height: 212), radius: 10)

        let glow = try #require(overlay.accentGlowLayer)
        for key in ["bounds", "position", "hidden", "shadowColor", "shadowPath", "shadowRadius", "shadowOpacity", "mask"] {
            #expect(glow.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
            #expect(glow.action(forKey: key) == nil, "expected nil resolved action for \(key)")
        }
        // Opacity stays preserved for Motion.feedback.transaction(.focus) in applyAccentGlowOpacity.
        #expect(glow.actions?["opacity"] == nil)

        let mask = try #require(glow.mask as? CAShapeLayer)
        for key in ["bounds", "position", "path"] {
            #expect(mask.actions?[key] is NSNull, "expected NSNull mask action entry for \(key)")
            #expect(mask.action(forKey: key) == nil, "expected nil resolved mask action for \(key)")
        }
    }
}
