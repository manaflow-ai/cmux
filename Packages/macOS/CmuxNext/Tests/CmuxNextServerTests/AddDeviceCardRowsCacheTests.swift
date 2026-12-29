import AppKit
import CmuxNextDesign
@testable import CmuxNextServer
import Testing

@MainActor @Suite struct AddDeviceCardRowsCacheTests {
    @Test func actionCardAndStatusBannersCacheThemeWritesAndInvalidateOnThemeChange() {
        _ = NSApplication.shared
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        let card = AddDeviceActionCard(rows: [row], width: 240)
        let neutralBanner = AddDeviceStatusBanner(text: "Waiting", tone: .neutral, width: 240)
        let dangerBanner = AddDeviceStatusBanner(text: "Error", tone: .danger, width: 240)

        var cardApplies = 0
        var neutralApplies = 0
        var dangerApplies = 0
        card.onApplyTheme = { cardApplies += 1 }
        neutralBanner.onApplyTheme = { neutralApplies += 1 }
        dangerBanner.onApplyTheme = { dangerApplies += 1 }

        let scope = ThemeScope(level: .room)
        let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x24292F))
        let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))
        scope.setOverride(ThemeSpec("light"), input: light, animated: false)
        scope.root(card)
        scope.root(neutralBanner)
        scope.root(dangerBanner)

        card.viewDidChangeEffectiveAppearance()
        neutralBanner.viewDidChangeEffectiveAppearance()
        dangerBanner.viewDidChangeEffectiveAppearance()
        #expect(cardApplies == 1)
        #expect(neutralApplies == 1)
        #expect(dangerApplies == 1)

        // Repeated window/appearance/backing passes hit cache.
        for view in [card, neutralBanner, dangerBanner] as [NSView] {
            view.viewDidMoveToWindow()
            view.viewDidChangeBackingProperties()
            view.viewDidChangeEffectiveAppearance()
        }
        #expect(cardApplies == 1)
        #expect(neutralApplies == 1)
        #expect(dangerApplies == 1)

        // ThemeScope light -> dark invalidates all three caches once.
        scope.setOverride(ThemeSpec("dark"), input: dark, animated: false)
        card.viewDidChangeEffectiveAppearance()
        neutralBanner.viewDidChangeEffectiveAppearance()
        dangerBanner.viewDidChangeEffectiveAppearance()
        #expect(cardApplies == 2)
        #expect(neutralApplies == 2)
        #expect(dangerApplies == 2)

        card.viewDidChangeEffectiveAppearance()
        neutralBanner.viewDidChangeEffectiveAppearance()
        dangerBanner.viewDidChangeEffectiveAppearance()
        #expect(cardApplies == 2)
        #expect(neutralApplies == 2)
        #expect(dangerApplies == 2)
    }
}
