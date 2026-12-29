import AppKit
@testable import CmuxNextDesign
import Foundation
import Testing

@MainActor @Suite struct ShortcutHintChipLayoutCacheTests {
    @Test func cachesLabelHeightAndThemeLayoutPassesAcrossRefreshes() {
        let reduceTransparency = ReduceTransparency(system: { true }, changes: NotificationCenter())
        let chip = ShortcutHintChipView(reduceTransparency: reduceTransparency)
        var heightMeasures = 0
        var layoutApplies = 0
        chip.measureLabelHeight = { label in
            heightMeasures += 1
            return label.intrinsicContentSize.height
        }
        chip.onLayoutApply = { layoutApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(chip)

        chip.text = "⌘1"
        chip.frame = NSRect(x: 0, y: 0, width: 32, height: 18)
        chip.layout()
        let afterFirst = layoutApplies
        #expect(heightMeasures == 1)
        #expect(afterFirst >= 1)

        chip.layout()
        #expect(heightMeasures == 1)
        #expect(layoutApplies == afterFirst)

        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        chip.layout()
        #expect(layoutApplies > afterFirst)

        let afterDark = layoutApplies
        chip.frame = NSRect(x: 0, y: 0, width: 40, height: 18)
        chip.layout()
        #expect(layoutApplies > afterDark)

        let afterResize = layoutApplies
        chip.text = "⌘12"
        chip.layout()
        #expect(heightMeasures == 2)
        #expect(layoutApplies >= afterResize)
    }
}
