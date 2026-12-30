import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct DisclosureChevronViewCacheTests {
    @Test func cachesTurnLayoutAndResolvedThemePaint() {
        let view = DisclosureChevronView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var turnWrites = 0
        var paintCalls = 0
        var layoutPasses = 0
        view.onSetTurn = { turnWrites += 1 }
        view.onPaint = { paintCalls += 1 }
        view.onLayoutPass = { layoutPasses += 1 }

        // Repeated non-animated setOpen with same state writes turn once.
        view.setOpen(false, animated: false)
        view.setOpen(false, animated: false)
        #expect(turnWrites == 1)

        view.setOpen(true, animated: false)
        view.setOpen(true, animated: false)
        #expect(turnWrites == 2)

        // Layout caches identical bounds and glyphSide, invalidates on resize or glyphSide change.
        view.layout()
        view.layout()
        #expect(layoutPasses == 1)

        view.glyphSide = 14
        view.layout()
        #expect(layoutPasses == 2)

        view.frame = NSRect(x: 0, y: 0, width: 20, height: 20)
        view.layout()
        #expect(layoutPasses == 3)

        // Paint caches identical resolved color and invalidates on color or theme change.
        view.performWithTheme { view.contentTintColor = Palette.textSecondary }
        let afterFirstPaint = paintCalls
        #expect(afterFirstPaint == 1)
        view.performWithTheme { view.contentTintColor = Palette.textSecondary }
        view.viewDidChangeEffectiveAppearance()
        #expect(paintCalls == afterFirstPaint)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.performWithTheme { view.contentTintColor = Palette.textSecondary }
        #expect(paintCalls == afterFirstPaint + 1)
        view.viewDidChangeEffectiveAppearance()
        #expect(paintCalls == afterFirstPaint + 1)
    }
}
