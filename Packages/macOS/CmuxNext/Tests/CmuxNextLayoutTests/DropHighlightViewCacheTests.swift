import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@Suite("DropHighlightView cache")
@MainActor
struct DropHighlightViewCacheTests {
    @Test func skipsDuplicateThemeApplyAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x141418),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let overlay = DropHighlightView(material: .opaque)
        host.addSubview(overlay)
        var applies = 0
        overlay.onApplyTheme = { applies += 1 }

        overlay.applyThemeIfNeeded()
        let first = applies
        overlay.applyThemeIfNeeded()
        overlay.viewDidMoveToWindow()
        overlay.viewDidChangeEffectiveAppearance()
        #expect(applies == first)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        overlay.viewDidChangeEffectiveAppearance()
        #expect(applies == first + 1)

        overlay.viewDidChangeEffectiveAppearance()
        #expect(applies == first + 1)
    }
}
