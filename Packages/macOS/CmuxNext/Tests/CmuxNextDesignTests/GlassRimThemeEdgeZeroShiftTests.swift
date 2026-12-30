import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor
struct GlassRimThemeEdgeZeroShiftTests {
    @Test func themeEdgeStrokeDisablesImplicitCoreAnimationActions() throws {
        let view = ThemeEdgeView(cornerRadius: 10)
        view.frame = NSRect(x: 0, y: 0, width: 180, height: 60)
        let stroke = try #require(view.layer?.sublayers?.first as? CAShapeLayer)

        for key in ["bounds", "position", "path", "lineWidth", "strokeColor"] {
            #expect(stroke.action(forKey: key) is NSNull, "ThemeEdgeView stroke should disable implicit action for \(key)")
        }

        view.color = NSColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 0.5)
        view.layout()
        #expect(stroke.animationKeys() ?? [] == [])
    }

    @Test func glassRimGradientAndStrokeDisableImplicitCoreAnimationActions() throws {
        let lookA = FloatingGlassLook(
            veil: .init(white: 0.11, alpha: 0.35),
            rimTop: .init(white: 1, alpha: 0.24),
            rimBottom: .init(white: 1, alpha: 0.06)
        )
        let lookB = FloatingGlassLook(
            veil: .init(white: 0.92, alpha: 0.35),
            rimTop: .init(white: 0, alpha: 0.16),
            rimBottom: .init(white: 0, alpha: 0.04)
        )
        let view = GlassRimView(cornerRadius: 12, look: lookA)
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        let stroke = try #require(view.gradient.mask as? CAShapeLayer)

        for key in ["bounds", "position", "colors", "locations"] {
            #expect(view.gradient.action(forKey: key) is NSNull, "GlassRimView gradient should disable implicit action for \(key)")
        }
        for key in ["bounds", "position", "path", "lineWidth"] {
            #expect(stroke.action(forKey: key) is NSNull, "GlassRimView stroke should disable implicit action for \(key)")
        }

        view.look = lookB
        view.layout()
        #expect(view.gradient.animationKeys() ?? [] == [])
        #expect(stroke.animationKeys() ?? [] == [])
    }
}
