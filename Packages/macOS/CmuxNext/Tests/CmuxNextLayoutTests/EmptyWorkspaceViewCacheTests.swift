import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct EmptyWorkspaceViewCacheTests {
    @Test func cachesResolvedThemeColorAcrossAppearanceCallbacks() {
        let view = EmptyWorkspaceView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var colorApplies = 0
        view.onApplyColors = { colorApplies += 1 }

        view.viewDidChangeEffectiveAppearance()
        let afterLight = colorApplies
        view.viewDidChangeEffectiveAppearance()
        view.viewDidMoveToWindow()
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLight + 1)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == afterLight + 1)
    }
}
