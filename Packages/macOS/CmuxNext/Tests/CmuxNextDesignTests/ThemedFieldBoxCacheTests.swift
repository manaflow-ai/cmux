import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct ThemedFieldBoxCacheTests {
    @Test func cachesThemeLayerStateAndInvalidatesOnEditingAndThemeChanges() {
        let field = NSTextField(string: "")
        let box = ThemedFieldBox(field: field, height: 28)
        var themeApplies = 0
        box.onApplyTheme = { themeApplies += 1 }

        let scope = ThemeScope(level: .room)
        var light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        light.accentColor = ThemeRGB(hex: 0x0969DA)
        var dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        dark.accentColor = ThemeRGB(hex: 0x58A6FF)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(box)

        box.applyTheme()
        let afterLight = themeApplies
        box.applyTheme()
        #expect(themeApplies == afterLight)

        // Editing state change invalidates cache; duplicate editing assignment is a no-op.
        box.editing = true
        #expect(themeApplies == afterLight + 1)
        box.editing = true
        #expect(themeApplies == afterLight + 1)
        box.applyTheme()
        #expect(themeApplies == afterLight + 1)

        // Switching theme scope light -> dark invalidates cache.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        box.applyTheme()
        #expect(themeApplies == afterLight + 2)
        box.applyTheme()
        #expect(themeApplies == afterLight + 2)
    }
}
