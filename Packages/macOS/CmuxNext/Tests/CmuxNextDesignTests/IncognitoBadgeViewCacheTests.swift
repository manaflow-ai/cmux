import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct IncognitoBadgeViewCacheTests {
    @Test func cachesCompactIconAndResolvedColorsAndInvalidatesOnAppearanceChange() {
        let badge = IncognitoBadgeView(title: "Incognito", help: "Incognito window")
        var iconResolutions = 0
        var colorApplies = 0
        badge.resolveCompactIcon = { side in
            iconResolutions += 1
            return NSImage(size: NSSize(width: side, height: side))
        }
        badge.onApplyColors = { colorApplies += 1 }
        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(badge)

        badge.setFrameSize(NSSize(width: 24, height: 24))
        badge.layoutSubtreeIfNeeded()
        badge.layoutSubtreeIfNeeded()
        #expect(iconResolutions == 1)

        badge.applyColors()
        let afterLight = colorApplies
        badge.applyColors()
        #expect(colorApplies == afterLight)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        badge.applyColors()
        #expect(colorApplies > afterLight)
    }
}
