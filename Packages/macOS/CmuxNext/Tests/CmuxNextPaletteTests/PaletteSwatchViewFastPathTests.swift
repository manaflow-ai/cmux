import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

@MainActor
struct PaletteSwatchViewFastPathTests {
    @Test func reusesStripeLayersWhenColorCountMatchesAndCachesLayoutAndBorder() {
        let view = PaletteSwatchView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        var layoutCount = 0
        var borderCount = 0
        view.onApplyLayout = { layoutCount += 1 }
        view.onApplyBorder = { borderCount += 1 }

        view.colors = [ThemeRGB(hex: 0x112233), ThemeRGB(hex: 0x445566), ThemeRGB(hex: 0x778899)]
        let initialIDs = view.stripes.map(ObjectIdentifier.init)
        #expect(initialIDs.count == 3)

        view.layout()
        #expect(layoutCount == 1)
        #expect(borderCount == 1)

        // Repeat steady-state layout skips both stripe placement and border writes.
        view.layout()
        #expect(layoutCount == 1)
        #expect(borderCount == 1)

        // Updating colors with the same stripe count reuses the existing CALayers in place.
        view.colors = [ThemeRGB(hex: 0xAABBCC), ThemeRGB(hex: 0xDDEEFF), ThemeRGB(hex: 0x123456)]
        #expect(view.stripes.map(ObjectIdentifier.init) == initialIDs)
        view.layout()
        #expect(layoutCount == 1)

        // Changing stripe count adjusts layers and triggers a fresh layout pass.
        view.colors = [ThemeRGB(hex: 0xFF0000)]
        #expect(view.stripes.count == 1)
        view.layout()
        #expect(layoutCount == 2)
    }
}
