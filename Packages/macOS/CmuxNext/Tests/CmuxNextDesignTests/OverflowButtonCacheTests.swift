import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite
struct OverflowButtonCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func themeAndCornerRadiusCacheAcrossRepeatedPasses() {
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        let button = OverflowButton(label: "More")
        scope.root(button)

        button.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        button.viewDidChangeEffectiveAppearance()
        button.updateLayer()
        let initialThemes = button.themeApplyCount
        #expect(button.cornerRadiusUpdateCount == 1)

        button.viewDidChangeEffectiveAppearance()
        button.updateLayer()
        button.updateLayer()
        #expect(button.themeApplyCount == initialThemes)
        #expect(button.cornerRadiusUpdateCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        button.viewDidChangeEffectiveAppearance()
        #expect(button.themeApplyCount == initialThemes + 1)

        button.hoverStyle = .circle
        button.updateLayer()
        #expect(button.cornerRadiusUpdateCount == 2)
    }
}
