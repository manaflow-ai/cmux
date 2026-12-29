import AppKit
@testable import CmuxNextDesign
import CmuxTheme
import QuartzCore
import Testing

@MainActor
struct BackdropAgentGlowZeroShiftTests {
    @Test func gradientDisablesImplicitGeometryAndColorActions() throws {
        let view = BackdropAgentGlowView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        let gradient = try #require(view.layer?.sublayers?.first as? CAGradientLayer)

        for key in ["bounds", "position", "colors"] {
            #expect(gradient.action(forKey: key) is NSNull, "gradient should disable implicit action for \(key)")
        }

        view.show(BackdropAgentGlow(level: .needsYou, color: ThemeColor(r: 0.9, g: 0.2, b: 0.2, a: 1)), fades: false)
        view.setFrameSize(NSSize(width: 400, height: 220))
        #expect(gradient.animationKeys() ?? [] == [])
    }
}
