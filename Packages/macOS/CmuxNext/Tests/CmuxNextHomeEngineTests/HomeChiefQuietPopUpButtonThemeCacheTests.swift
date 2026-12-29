import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

@Suite("HomeChiefQuietPopUpButton theme cache")
@MainActor
struct HomeChiefQuietPopUpButtonThemeCacheTests {
    @Test func skipsDuplicateThemeApplyAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x151518),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 40))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let popUp = HomeChiefQuietPopUpButton(frame: NSRect(x: 0, y: 0, width: 140, height: 28), pullsDown: false)
        popUp.addItems(withTitles: ["Auto", "Always"])
        host.addSubview(popUp)

        var applies = 0
        popUp.onApplyTheme = { applies += 1 }

        popUp.applyTheme()
        let first = applies
        popUp.applyTheme()
        popUp.viewDidChangeEffectiveAppearance()
        #expect(applies == first)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        popUp.viewDidChangeEffectiveAppearance()
        #expect(applies == first + 1)

        popUp.viewDidChangeEffectiveAppearance()
        #expect(applies == first + 1)
    }
}
