import AppKit
@testable import CmuxNextApps
import CmuxNextDesign
import Testing

@MainActor
@Suite
struct AppStorePartsCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func surfaceAndShotViewsSkipRedundantLayerPaintsUntilThemeChanges() {
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)

        let surface = AppStoreSurfaceView()
        surface.fill = { Palette.hoverFill }
        scope.root(surface)
        surface.updateLayer()
        #expect(surface.surfacePaintCount == 1)

        surface.updateLayer()
        surface.updateLayer()
        #expect(surface.surfacePaintCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        surface.updateLayer()
        #expect(surface.surfacePaintCount == 2)

        let shot = AppStoreShotView(image: NSImage(size: NSSize(width: 80, height: 50)), width: 80, label: "Shot")
        scope.root(shot)
        shot.updateLayer()
        #expect(shot.borderPaintCount == 1)
        shot.updateLayer()
        #expect(shot.borderPaintCount == 1)

        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        shot.updateLayer()
        #expect(shot.borderPaintCount == 2)
    }
}
