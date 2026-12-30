import AppKit
@testable import CmuxNextDesign
import CmuxTheme
import Testing

@MainActor @Suite struct BackdropAgentGlowViewFastPathTests {
    @Test func disablesImplicitGradientActionsAndCachesGradientColorAcrossLevelChanges() {
        let view = BackdropAgentGlowView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        #expect(view.layerContentsRedrawPolicy == .never)
        #expect(view.gradient.actions?["bounds"] is NSNull)
        #expect(view.gradient.actions?["position"] is NSNull)
        #expect(view.gradient.actions?["colors"] is NSNull)

        let blue = ThemeRGB(hex: 0x3380E6)
        let green = ThemeRGB(hex: 0x33CC66)
        view.show(BackdropAgentGlow(level: .working, color: blue), fades: false)
        #expect(view.appliedGradientColor == blue)
        #expect(!view.isHidden)
        #expect(view.gradient.opacity == BackdropAgentGlow(level: .working, color: blue).opacity)

        // Escalating level on the same machine color updates opacity without changing appliedGradientColor.
        view.show(BackdropAgentGlow(level: .needsYou, color: blue), fades: false)
        #expect(view.appliedGradientColor == blue)
        #expect(view.gradient.opacity == 1)

        // Switching machine color updates appliedGradientColor.
        view.show(BackdropAgentGlow(level: .needsYou, color: green), fades: false)
        #expect(view.appliedGradientColor == green)
    }
}
