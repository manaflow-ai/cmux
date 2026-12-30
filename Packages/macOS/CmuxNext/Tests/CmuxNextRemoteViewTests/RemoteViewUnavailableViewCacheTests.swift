import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteViewUnavailableViewCacheTests {
    @Test func cachesStatusChipAndUnavailableCardColorsAcrossRepeatedPasses() {
        let chip = RemoteStatusChip(text: "Running", live: true)
        var chipApplies = 0
        chip.onApplyColors = { chipApplies += 1 }

        var light = RemotePaneColors()
        light.badgeFill = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.94, alpha: 1)
        light.success = NSColor(srgbRed: 0.12, green: 0.68, blue: 0.30, alpha: 1)
        light.textSecondary = NSColor(srgbRed: 0.35, green: 0.35, blue: 0.38, alpha: 1)

        var dark = light
        dark.badgeFill = NSColor(srgbRed: 0.18, green: 0.18, blue: 0.20, alpha: 1)
        dark.textSecondary = NSColor(srgbRed: 0.72, green: 0.72, blue: 0.76, alpha: 1)

        chip.apply(light)
        #expect(chipApplies == 1)

        // Identical resolved colors hit the chip cache.
        chip.apply(light)
        chip.apply(light)
        #expect(chipApplies == 1)

        // Distinct resolved colors invalidate the chip cache.
        chip.apply(dark)
        #expect(chipApplies == 2)

        chip.apply(dark)
        #expect(chipApplies == 2)

        // Card-level refreshColors skips repeated appearance notifications with unchanged colors.
        let card = RemoteViewUnavailableView(content: .confirm(host: "mac-studio"))
        var cardRefreshes = 0
        card.onRefreshColors = { cardRefreshes += 1 }
        card.viewDidChangeEffectiveAppearance()
        #expect(cardRefreshes == 1)

        card.viewDidChangeEffectiveAppearance()
        card.viewDidMoveToWindow()
        #expect(cardRefreshes == 1)
    }
}
