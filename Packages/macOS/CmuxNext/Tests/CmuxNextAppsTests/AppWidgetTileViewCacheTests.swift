import AppKit
import CmuxNextDesign
@testable import CmuxNextApps
import Testing

@MainActor
@Suite
struct AppWidgetTileViewCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func layoutAndThemeCacheAcrossRepeatedPasses() {
        let client = AppsClient(transport: AppWidgetSidebarTests.Transport())
        let impl = AppImplementation(interface: AppImplementation.widget, export: "renderClock")
        let mount = AppMount(
            id: "m1",
            appID: "local/clock",
            implementation: impl,
            isPreview: false,
            surface: "sidebar",
            bundleDirectory: nil,
            client: client
        )
        let tile = AppWidgetTileView(instance: "w1", mount: mount)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        scope.root(tile)

        var hintMeasures = 0
        tile.measureHintSize = { _ in
            hintMeasures += 1
            return NSSize(width: 48, height: 14)
        }

        tile.frame = NSRect(x: 0, y: 0, width: 120, height: 120)
        tile.layout()
        tile.updateLayer()
        #expect(tile.layoutApplyCount == 1)
        #expect(hintMeasures == 0)
        #expect(tile.cardLayerUpdateCount == 1)
        let initialThemeApplies = tile.themeApplyCount

        tile.layout()
        tile.updateLayer()
        tile.viewDidChangeEffectiveAppearance()
        #expect(tile.layoutApplyCount == 1)
        #expect(tile.cardLayerUpdateCount == 1)
        #expect(tile.themeApplyCount == initialThemeApplies)

        tile.isEditing = true
        tile.layout()
        #expect(tile.layoutApplyCount == 2)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        tile.viewDidChangeEffectiveAppearance()
        tile.updateLayer()
        #expect(tile.themeApplyCount == initialThemeApplies + 1)
        #expect(tile.cardLayerUpdateCount == 2)
    }
}
