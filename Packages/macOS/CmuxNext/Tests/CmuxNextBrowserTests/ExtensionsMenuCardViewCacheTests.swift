import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import Testing

@Suite("ExtensionsMenuCardView cache")
@MainActor
struct ExtensionsMenuCardViewCacheTests {
    @Test func skipsDuplicateThemeApplyAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x141417),
            foreground: ThemeRGB(hex: 0xF3F3F5)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 220))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let card = ExtensionsMenuCardView(content: ExtensionsMenuView())
        host.addSubview(card)
        var applies = 0
        card.onApplyColors = { applies += 1 }

        card.applyColors()
        let afterFirst = applies
        card.applyColors()
        card.viewDidChangeEffectiveAppearance()
        card.viewDidMoveToWindow()
        #expect(applies == afterFirst)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        card.applyColors()
        #expect(applies == afterFirst + 1)

        card.applyColors()
        #expect(applies == afterFirst + 1)
    }
}
