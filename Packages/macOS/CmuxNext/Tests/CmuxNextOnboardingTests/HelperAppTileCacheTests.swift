import AppKit
import CmuxNextDesign
@testable import CmuxNextOnboarding
import Foundation
import Testing

@MainActor
@Suite
struct HelperAppTileCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func layoutAndThemeCacheAcrossRepeatedPasses() {
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        let tile = HelperAppTile(appURL: URL(fileURLWithPath: "/Applications/Safari.app"), image: NSImage(size: NSSize(width: 24, height: 24)))
        scope.root(tile)

        tile.frame = NSRect(x: 0, y: 0, width: 220, height: HelperAppTile.height)
        tile.layout()
        tile.viewDidChangeEffectiveAppearance()
        let initialThemes = tile.themeApplyCount
        #expect(tile.layoutApplyCount == 1)

        tile.layout()
        tile.layout()
        tile.viewDidChangeEffectiveAppearance()
        #expect(tile.layoutApplyCount == 1)
        #expect(tile.themeApplyCount == initialThemes)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        tile.viewDidChangeEffectiveAppearance()
        #expect(tile.themeApplyCount == initialThemes + 1)

        tile.frame = NSRect(x: 0, y: 0, width: 260, height: HelperAppTile.height)
        tile.layout()
        #expect(tile.layoutApplyCount == 2)
    }
}
