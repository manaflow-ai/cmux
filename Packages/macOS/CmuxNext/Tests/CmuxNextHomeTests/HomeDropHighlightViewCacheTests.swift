import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeDropHighlightViewCacheTests {
    @Test func cachesResolvedFocusRingColorsAcrossDragShowsAndInvalidatesOnThemeChange() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
        let highlight = HomeDropHighlightView(frame: host.bounds)
        host.addSubview(highlight)

        var themeApplies = 0
        highlight.onApplyTheme = { themeApplies += 1 }

        let scope = ThemeScope(level: .room)
        var light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        light.accentColor = ThemeRGB(hex: 0x0969DA)
        var dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        dark.accentColor = ThemeRGB(hex: 0x58A6FF)
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(host)

        highlight.applyTheme()
        let afterLight = themeApplies
        highlight.applyTheme()
        #expect(themeApplies == afterLight)

        // Repeated show(true) / show(false) cycles under the same theme reuse cached layer colors.
        highlight.show(true)
        #expect(themeApplies == afterLight)
        highlight.show(false)
        highlight.show(true)
        #expect(themeApplies == afterLight)

        // Theme + accent change invalidates cache.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        highlight.applyTheme()
        #expect(themeApplies == afterLight + 1)
        highlight.applyTheme()
        #expect(themeApplies == afterLight + 1)
    }
}
