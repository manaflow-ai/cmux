import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor
@Suite(.serialized)
struct BackdropAgentGlowViewCacheTests {
    @Test func gradientColorsCacheAcrossLevelChangesAndRecoverFromDrift() {
        let view = BackdropAgentGlowView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var colorApplies = 0
        var opacityApplies = 0
        view.onGradientColorsApply = { colorApplies += 1 }
        view.onImmediateOpacityApply = { opacityApplies += 1 }

        let amber = ThemeRGB(hex: 0xF5A623)
        let cyan = ThemeRGB(hex: 0x38BDF8)

        view.show(BackdropAgentGlow(level: .working, color: amber), fades: false)
        #expect(colorApplies == 1)
        #expect(opacityApplies == 1)
        #expect(!view.isHidden)

        // Repeating the identical glow is a full cache hit.
        view.show(BackdropAgentGlow(level: .working, color: amber), fades: false)
        #expect(colorApplies == 1)
        #expect(opacityApplies == 1)

        // Escalating level with the same machine color updates opacity without rebuilding gradient colors.
        view.show(BackdropAgentGlow(level: .needsYou, color: amber), fades: false)
        #expect(colorApplies == 1)
        #expect(opacityApplies == 2)

        // Switching to a different machine color invalidates the gradient color cache.
        view.show(BackdropAgentGlow(level: .needsYou, color: cyan), fades: false)
        #expect(colorApplies == 2)
        #expect(opacityApplies == 2)

        // External layer drift invalidates the fast path and restores gradient colors.
        if let gradient = view.layer?.sublayers?.first as? CAGradientLayer {
            gradient.colors = nil
        }
        view.show(BackdropAgentGlow(level: .needsYou, color: cyan), fades: false)
        #expect(colorApplies == 3)

        // Returning to calm hides the view and keeps repeat calm calls a no-op.
        view.show(.calm, fades: false)
        #expect(view.isHidden)
        #expect(opacityApplies == 3)
        view.show(.calm, fades: false)
        #expect(opacityApplies == 3)
    }
}
