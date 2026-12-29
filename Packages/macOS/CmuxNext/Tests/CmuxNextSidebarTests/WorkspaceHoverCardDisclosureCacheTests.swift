import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct WorkspaceHoverCardDisclosureCacheTests {
    @Test func cachesSizesLayoutAndResolvedThemeColors() {
        let view = WorkspaceHoverCardDisclosure()
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var sizeApplies = 0
        var layoutPasses = 0
        var colorApplies = 0
        var paintCalls = 0
        view.onApplySizes = { sizeApplies += 1 }
        view.onLayoutPass = { layoutPasses += 1 }
        view.onApplyColors = { colorApplies += 1 }
        view.onPaint = { paintCalls += 1 }

        // Init already ran applySizes once; repeat applySizes at unchanged density is a no-op.
        view.applySizes()
        #expect(sizeApplies == 0)

        view.layout()
        view.layout()
        #expect(layoutPasses == 1)

        view.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        view.layout()
        #expect(layoutPasses == 2)

        view.applyColors()
        let afterLightColors = colorApplies
        let afterLightPaint = paintCalls
        #expect(afterLightColors == 1)
        #expect(afterLightPaint == 1)

        view.applyColors()
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLightColors)
        #expect(paintCalls == afterLightPaint)

        // Theme switch invalidates ColorsKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLightColors + 1)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLightColors + 1)

        // Density switch invalidates SizesKey cleanly.
        DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            view.applySizes()
        }
        let afterCompact = sizeApplies
        DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
            view.applySizes()
        }
        #expect(sizeApplies > afterCompact)
    }
}
