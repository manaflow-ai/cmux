import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct ExtensionActionButtonCacheTests {
    @Test func cachesResolvedFillAcrossHighlightMenuAndThemeChanges() {
        let button = ExtensionActionButton(actionID: "ext.demo")
        var fillUpdates = 0
        button.onUpdateFill = { fillUpdates += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(button)

        button.viewDidChangeEffectiveAppearance()
        #expect(fillUpdates == 1)

        // Repeated appearance passes and no-op highlight/menu writes hit the fill cache.
        button.viewDidChangeEffectiveAppearance()
        button.isHighlighted = false
        button.isMenuOpen = false
        #expect(fillUpdates == 1)

        // Opening menu switches to selectionFill and invalidates the cache.
        button.isMenuOpen = true
        #expect(fillUpdates == 2)

        button.isMenuOpen = true
        button.viewDidChangeEffectiveAppearance()
        #expect(fillUpdates == 2)

        // Light -> dark theme switch invalidates resolved selectionFill.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        button.viewDidChangeEffectiveAppearance()
        #expect(fillUpdates == 3)

        button.viewDidChangeEffectiveAppearance()
        #expect(fillUpdates == 3)
    }
}
