import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextMacScreen
import Testing

@Suite("MacScreenThemedView cache")
@MainActor
struct MacScreenThemedViewCacheTests {
    @Test func skipsDuplicateColorResolutionAndRefreshesOnThemeSwitch() {
        let light = ThemeInput(
            background: ThemeRGB(hex: 0xF7F7F7),
            foreground: ThemeRGB(hex: 0x111111)
        )
        let dark = ThemeInput(
            background: ThemeRGB(hex: 0x151518),
            foreground: ThemeRGB(hex: 0xF2F2F4)
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        let themed = MacScreenThemedView(frame: host.bounds)
        host.addSubview(themed)

        var resolves = 0
        themed.onResolveColors = { resolves += 1 }

        themed.resolveColors()
        let first = resolves
        themed.resolveColors()
        themed.viewDidMoveToWindow()
        themed.viewDidChangeEffectiveAppearance()
        #expect(resolves == first)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        themed.viewDidChangeEffectiveAppearance()
        #expect(resolves == first + 1)

        themed.viewDidChangeEffectiveAppearance()
        #expect(resolves == first + 1)
    }
}
