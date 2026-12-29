import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import Testing

@MainActor
struct PaletteSwatchViewFastPathTests {
    @Test func reusesStripeLayersWhenColorCountMatchesAndCachesLayoutAndBorder() {
        let view = PaletteSwatchView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))

        view.colors = [ThemeRGB(hex: 0x112233), ThemeRGB(hex: 0x445566), ThemeRGB(hex: 0x778899)]
        let initialIDs = view.stripes.map(ObjectIdentifier.init)
        #expect(initialIDs.count == 3)

        view.layout()
        let initialLayout = view.appliedLayoutKey
        let initialBorder = view.appliedBorderKey
        #expect(initialLayout != nil)
        #expect(initialBorder != nil)

        // Repeat steady-state layout preserves both cached keys.
        view.layout()
        #expect(view.appliedLayoutKey == initialLayout)
        #expect(view.appliedBorderKey == initialBorder)

        // Updating colors with the same stripe count reuses the existing CALayers in place without invalidating layout.
        view.colors = [ThemeRGB(hex: 0xAABBCC), ThemeRGB(hex: 0xDDEEFF), ThemeRGB(hex: 0x123456)]
        #expect(view.stripes.map(ObjectIdentifier.init) == initialIDs)
        #expect(view.appliedLayoutKey == initialLayout)

        // Changing stripe count adjusts layers, invalidates cached layout, and updates on next layout.
        view.colors = [ThemeRGB(hex: 0xFF0000)]
        #expect(view.stripes.count == 1)
        #expect(view.appliedLayoutKey == nil)
        view.layout()
        #expect(view.appliedLayoutKey != nil)
        #expect(view.appliedLayoutKey != initialLayout)
    }
}
