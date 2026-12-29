import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct LiveModeBadgeViewCacheTests {
    @Test func cachesResolvedThemeColorsAndInvalidatesOnAppearanceChange() {
        let badge = LiveModeBadgeView(title: "Live mode", help: "Live code build", identifier: "window.liveMode.badge")
        var colorApplies = 0
        badge.onApplyColors = { colorApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(badge)

        badge.applyColors()
        let afterLight = colorApplies
        badge.applyColors()
        #expect(colorApplies == afterLight)

        badge.frame = NSRect(x: 0, y: 0, width: 92, height: 20)
        badge.layoutSubtreeIfNeeded()
        #expect(badge.layer?.cornerRadius == Metrics.chipCornerRadius(height: 20))

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        badge.applyColors()
        #expect(colorApplies == afterLight + 1)
        badge.applyColors()
        #expect(colorApplies == afterLight + 1)
    }
}
