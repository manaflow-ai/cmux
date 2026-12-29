import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct CmuxDialogFieldBoxCacheTests {
    @Test func cachesThemeLayerStateAndInvalidatesOnHoverEditingAndThemeChanges() {
        let field = NSTextField(string: "")
        let box = CmuxDialogFieldBox(field: field, height: 32)
        var themeApplies = 0
        box.onApplyTheme = { themeApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(box)

        box.applyTheme()
        let afterLight = themeApplies
        box.applyTheme()
        #expect(themeApplies == afterLight)

        // Hover and editing transitions invalidate cache; duplicate writes are no-ops.
        box.hovering = true
        #expect(themeApplies == afterLight + 1)
        box.hovering = true
        #expect(themeApplies == afterLight + 1)
        box.editing = true
        #expect(themeApplies == afterLight + 2)
        box.editing = true
        #expect(themeApplies == afterLight + 2)

        // Switching theme scope light -> dark invalidates cache.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        box.applyTheme()
        #expect(themeApplies == afterLight + 3)
        box.applyTheme()
        #expect(themeApplies == afterLight + 3)
    }
}
