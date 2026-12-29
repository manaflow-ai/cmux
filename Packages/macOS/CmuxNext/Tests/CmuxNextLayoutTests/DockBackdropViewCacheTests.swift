import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct DockBackdropViewCacheTests {
    @Test func cachesPlacementAndResolvedThemeColorsAcrossSteadyCalls() {
        let view = DockBackdropView(frame: .zero)
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var placements = 0
        var colorApplies = 0
        view.onPlace = { placements += 1 }
        view.onApplyColors = { colorApplies += 1 }

        let cover = CGRect(x: 0, y: 0, width: 320, height: 500)
        let column = CGRect(x: 8, y: 8, width: 304, height: 484)
        view.place(cover: cover, column: column, paneCornerRadius: 10)
        #expect(placements == 1)
        #expect(colorApplies == 1)

        // Repeat placement and appearance callbacks with identical inputs skip path & theme work.
        view.place(cover: cover, column: column, paneCornerRadius: 10)
        view.viewDidChangeEffectiveAppearance()
        view.viewDidMoveToWindow()
        #expect(placements == 1)
        #expect(colorApplies == 1)

        // New corner radius updates paths once without re-applying unchanged colors.
        view.place(cover: cover, column: column, paneCornerRadius: 14)
        #expect(placements == 2)
        #expect(colorApplies == 1)

        // Theme switch invalidates ThemeKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == 2)
    }
}
