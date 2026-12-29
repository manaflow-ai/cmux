import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarDecorationViewCacheTests {
    @Test func cachesGapThemeAndCornerRadiusAcrossDragFrames() {
        let view = SidebarDecorationView(frame: NSRect(x: 0, y: 0, width: 220, height: 400))
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(view)

        var colorUpdates = 0
        view.onUpdateColors = { colorUpdates += 1 }

        // First setGap under light scope primes the cache; subsequent drag frames reuse it.
        view.setGap(CGRect(x: 8, y: 40, width: 204, height: 28), animated: false)
        let afterLight = colorUpdates
        view.setGap(CGRect(x: 8, y: 72, width: 204, height: 28), animated: false)
        view.setGap(CGRect(x: 8, y: 104, width: 204, height: 28), animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == afterLight)

        // Theme switch invalidates ThemeKey once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        view.viewDidChangeEffectiveAppearance()
        #expect(colorUpdates == afterLight + 1)
        view.setGap(CGRect(x: 8, y: 136, width: 204, height: 28), animated: false)
        #expect(colorUpdates == afterLight + 1)

        // Density switch invalidates rowCornerRadius cleanly.
        DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            view.setGap(CGRect(x: 8, y: 168, width: 204, height: 28), animated: false)
        }
        let afterCompact = colorUpdates
        DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
            view.setGap(CGRect(x: 8, y: 200, width: 204, height: 28), animated: false)
        }
        #expect(colorUpdates > afterCompact)
    }
}
