import AppKit
import CmuxHomeRender
import CmuxNextDesign
@testable import CmuxNextHome
import CmuxNextHomeModel
import Testing

@MainActor
@Suite
struct HomeChatColorsPartsCacheTests {
    private static let light = ThemeInput(
        background: ThemeRGB(hex: 0xF5F5F7),
        foreground: ThemeRGB(hex: 0x1D1D1F)
    )
    private static let dark = ThemeInput(
        background: ThemeRGB(hex: 0x1E1E1E),
        foreground: ThemeRGB(hex: 0xE5E5E7)
    )

    @Test func previewAndBubbleSkipUnchangedShowsAndLayerUpdates() {
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        let preview = HomeChatColorsPreviewView()
        scope.root(preview)

        let design = DesignSettings()
        let lightShown = preview.performWithTheme {
            HomeChatColorsPreview.resolveInScope(HomeBubbleColors(), design: design)
        }
        preview.show(lightShown)
        preview.updateLayer()
        #expect(preview.showApplyCount == 1)
        #expect(preview.layerUpdateCount == 1)

        preview.show(lightShown)
        preview.updateLayer()
        #expect(preview.showApplyCount == 1)
        #expect(preview.layerUpdateCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        let darkShown = preview.performWithTheme {
            HomeChatColorsPreview.resolveInScope(HomeBubbleColors(), design: design)
        }
        preview.show(darkShown)
        preview.updateLayer()
        #expect(preview.showApplyCount == 2)
        #expect(preview.layerUpdateCount == 2)
    }

    @Test func swatchAllocatesRingLazilyAndCachesAcrossRepeatedLayout() {
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("light"), input: Self.light, animated: false)
        let swatch = HomeChatColorSwatch(color: HomeColor.rgb255(10, 132, 255), auto: false)
        scope.root(swatch)

        swatch.layout()
        swatch.viewDidChangeEffectiveAppearance()
        #expect(!swatch.hasRingLayer)
        #expect(swatch.ringUpdateCount == 0)

        swatch.isSelected = true
        #expect(swatch.hasRingLayer)
        #expect(swatch.ringUpdateCount == 1)

        swatch.layout()
        swatch.viewDidChangeEffectiveAppearance()
        #expect(swatch.ringUpdateCount == 1)

        scope.setOverride(ThemeSpec("dark"), input: Self.dark, animated: false)
        swatch.viewDidChangeEffectiveAppearance()
        #expect(swatch.ringUpdateCount == 2)
    }
}
