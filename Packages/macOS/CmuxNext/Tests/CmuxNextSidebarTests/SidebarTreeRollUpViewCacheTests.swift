import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarTreeRollUpViewCacheTests {
    @Test func cachesConfigureMeasurementsLayoutDensityAndThemeTint() {
        let view = SidebarTreeRollUpView(frame: NSRect(x: 0, y: 0, width: 96, height: 20))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var configureWrites = 0
        var tintCalls = 0
        var chipMeasures = 0
        var layoutPasses = 0
        view.onConfigureWrite = { configureWrites += 1 }
        view.onTint = { tintCalls += 1 }
        view.measureChipSize = { label in
            chipMeasures += 1
            return label.intrinsicContentSize
        }
        view.onLayoutPass = { layoutPasses += 1 }

        let rollUp = SidebarTreeRollUp(blocked: 1, failed: 2)
        view.configure(rollUp)
        #expect(configureWrites == 1)
        #expect(tintCalls == 1)
        #expect(!view.isHidden)

        // Repeat configure with identical rollUp skips label writes and re-tint.
        view.configure(rollUp)
        #expect(configureWrites == 1)
        #expect(tintCalls == 1)

        // intrinsicContentSize and layout() share cached chip measurements.
        _ = view.intrinsicContentSize
        #expect(chipMeasures == 2)
        view.layout()
        #expect(chipMeasures == 2)
        #expect(layoutPasses == 1)

        // Repeat layout at identical bounds and density skips frame/layer writes.
        view.layout()
        #expect(layoutPasses == 1)

        // Density change invalidates LayoutKey and runs layout cleanly.
        DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            view.layout()
        }
        let afterCompact = layoutPasses
        DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
            view.layout()
        }
        #expect(layoutPasses > afterCompact)

        // Theme switch invalidates TintKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(tintCalls == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(tintCalls == 2)

        // Updated roll-up invalidates only changed chip measurements.
        view.configure(SidebarTreeRollUp(blocked: 1, failed: 3))
        #expect(configureWrites == 2)
        _ = view.intrinsicContentSize
        #expect(chipMeasures == 3)
    }
}
