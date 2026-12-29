import AppKit
import CmuxNextBrowserCore
import CmuxNextDesign
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct PageGoneViewCacheTests {
    @Test func skipsRedundantShowAndCachesResolvedThemeColors() {
        let view = PageGoneView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var showWrites = 0
        var colorUpdates = 0
        view.onShowWrite = { showWrites += 1 }
        view.onUpdateColors = { colorUpdates += 1 }

        let exit = BrowserProcessExit(reason: .outOfMemory, code: 9, engine: .cef)
        view.show(exit)
        #expect(showWrites == 1)
        #expect(colorUpdates == 1)
        #expect(!view.isHidden)

        // Repeat show with identical exit while visible skips label & color rewrites.
        view.show(exit)
        view.viewDidChangeEffectiveAppearance()
        #expect(showWrites == 1)
        #expect(colorUpdates == 1)

        // Hiding and re-showing the same exit unhides cleanly.
        view.isHidden = true
        view.show(exit)
        #expect(showWrites == 2)
        #expect(!view.isHidden)
        #expect(colorUpdates == 1)

        // Switching theme invalidates the cached theme key once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == 2)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == 2)

        // Different exit reason refreshes labels without re-applying unchanged colors.
        view.show(BrowserProcessExit(reason: .crashed, code: 11, engine: .cef))
        #expect(showWrites == 3)
        #expect(colorUpdates == 2)
    }
}
