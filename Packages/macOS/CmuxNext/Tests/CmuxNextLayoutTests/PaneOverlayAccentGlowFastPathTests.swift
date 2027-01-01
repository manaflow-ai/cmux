import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import QuartzCore
import Testing

@MainActor
struct PaneOverlayAccentGlowFastPathTests {
    @Test func layoutAccentGlowReusesShadowAndMaskPathsAcrossOriginMoves() throws {
        let overlay = PaneOverlayView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        overlay.accentGlow = ThemeFlourishes.Glow(
            dark: ThemeRGB(hex: 0x3366FF),
            light: ThemeRGB(hex: 0x2255EE),
            radius: 10,
            opacity: 0.4
        )

        overlay.layoutAccentGlow(rect: CGRect(x: 10, y: 20, width: 320, height: 200), radius: 12)
        let glowLayer = try #require(overlay.accentGlowLayer)
        let firstShadow = try #require(glowLayer.shadowPath)
        let maskLayer = try #require(glowLayer.mask as? CAShapeLayer)
        let firstMask = try #require(maskLayer.path)

        // Pure origin translation preserves both shadowPath and even-odd cutout mask path.
        overlay.layoutAccentGlow(rect: CGRect(x: 44, y: 20, width: 320, height: 200), radius: 12)
        #expect(ObjectIdentifier(try #require(glowLayer.shadowPath)) == ObjectIdentifier(firstShadow))
        #expect(ObjectIdentifier(try #require(maskLayer.path)) == ObjectIdentifier(firstMask))
        #expect(glowLayer.frame == CGRect(x: 44, y: 20, width: 320, height: 200))

        // Size change rebuilds both paths for the new geometry.
        overlay.layoutAccentGlow(rect: CGRect(x: 44, y: 20, width: 360, height: 200), radius: 12)
        #expect(ObjectIdentifier(try #require(glowLayer.shadowPath)) != ObjectIdentifier(firstShadow))
        #expect(ObjectIdentifier(try #require(maskLayer.path)) != ObjectIdentifier(firstMask))
    }
}
