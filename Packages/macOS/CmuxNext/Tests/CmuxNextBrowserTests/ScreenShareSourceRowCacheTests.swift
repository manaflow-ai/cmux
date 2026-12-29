import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct ScreenShareSourceRowCacheTests {
    @Test func cachesResolvedLookAcrossRepeatedSelectionAndThemeChanges() {
        let row = ScreenShareSourceRow(title: "Entire Screen", detail: "3024 × 1964", height: 32)
        var lookApplies = 0
        row.onUpdateLook = { lookApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(row)

        row.viewDidChangeEffectiveAppearance()
        let afterLight = lookApplies
        #expect(afterLight >= 1)

        // Repeated appearance notifications and no-op selection writes hit the look cache.
        row.viewDidChangeEffectiveAppearance()
        row.isSelected = false
        #expect(lookApplies == afterLight)

        // Selection toggle invalidates the look cache.
        row.isSelected = true
        #expect(lookApplies == afterLight + 1)

        row.isSelected = true
        row.viewDidChangeEffectiveAppearance()
        #expect(lookApplies == afterLight + 1)

        // Light -> dark theme switch invalidates resolved colors.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        row.viewDidChangeEffectiveAppearance()
        #expect(lookApplies == afterLight + 2)

        row.viewDidChangeEffectiveAppearance()
        #expect(lookApplies == afterLight + 2)
    }
}
