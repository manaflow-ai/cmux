import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct PageInfoIconButtonCacheTests {
    @Test func cachesResolvedThemeAndHoverColorsAcrossRepeatedUpdatesAndThemeChanges() {
        let button = PageInfoIconButton(symbol: "xmark", label: "Close") {}
        var colorApplies = 0
        button.onApplyColors = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(button)

        button.applyColors()
        #expect(colorApplies == 1)

        // Repeated appearance/window calls and no-op hover writes hit the color cache.
        button.applyColors()
        button.viewDidChangeEffectiveAppearance()
        button.viewDidMoveToWindow()
        button.isHovering = false
        #expect(colorApplies == 1)

        // Hover transition invalidates the cached fill color.
        button.isHovering = true
        #expect(colorApplies == 2)

        button.isHovering = true
        button.applyColors()
        #expect(colorApplies == 2)

        // Light -> dark theme switch invalidates resolved colors.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        button.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 3)

        button.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 3)
    }
}
