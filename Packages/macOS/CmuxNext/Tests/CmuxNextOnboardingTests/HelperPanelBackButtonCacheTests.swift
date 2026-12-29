import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextOnboarding
import Testing

@Suite("HelperPanelBackButton cache")
@MainActor
struct HelperPanelBackButtonCacheTests {
    @Test func skipsDuplicateLayoutAndAppearanceAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x141418),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 120))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let button = HelperPanelBackButton(target: nil, action: nil)
        button.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        host.addSubview(button)

        var layouts = 0
        var themes = 0
        button.onLayoutHover = { layouts += 1 }
        button.onApplyTheme = { themes += 1 }

        button.layout()
        button.layout()
        #expect(layouts == 1)

        button.frame = NSRect(x: 0, y: 0, width: 32, height: 32)
        button.layout()
        #expect(layouts == 2)

        button.applyTheme()
        let firstThemes = themes
        button.applyTheme()
        button.viewDidChangeEffectiveAppearance()
        #expect(themes == firstThemes)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        button.viewDidChangeEffectiveAppearance()
        #expect(themes == firstThemes + 1)

        button.viewDidChangeEffectiveAppearance()
        #expect(themes == firstThemes + 1)
    }
}
