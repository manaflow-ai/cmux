import AppKit
@testable import CmuxNextDesign
import Testing

@Suite("SignInBackendLabel cache")
@MainActor
struct SignInBackendLabelCacheTests {
    @Test func skipsDuplicateAppearanceAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x151518),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let label = SignInBackendLabel("Signs in to cmux.com")
        host.addSubview(label)
        var applies = 0
        label.onApplyColors = { applies += 1 }

        label.viewDidMoveToWindow()
        let afterFirst = applies
        label.viewDidMoveToWindow()
        label.viewDidChangeEffectiveAppearance()
        #expect(applies == afterFirst)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        label.viewDidChangeEffectiveAppearance()
        #expect(applies == afterFirst + 1)

        label.viewDidChangeEffectiveAppearance()
        #expect(applies == afterFirst + 1)
    }
}
