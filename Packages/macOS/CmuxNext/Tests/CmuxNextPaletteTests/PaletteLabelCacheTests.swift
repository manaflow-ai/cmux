import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
@Suite struct PaletteLabelCacheTests {
    @Test func paletteLabelCachesToneAndInvalidatesOnAppearanceToneChangeAndExternalOverride() {
        _ = NSApplication.shared
        let label = PaletteLabel(labelWithString: "Commands")
        label.appearance = NSAppearance(named: .aqua)

        var toneApplies = 0
        label.onApplyTone = { toneApplies += 1 }

        // First assignment of default tone (.primary) applies once before window attach.
        label.tone = .primary
        #expect(toneApplies == 1)

        // Repeat identical tone & appearance notifications hit cache.
        label.tone = .primary
        label.viewDidChangeEffectiveAppearance()
        label.viewDidMoveToWindow()
        #expect(toneApplies == 1)

        // Changing tone invalidates cache.
        label.tone = .secondary
        #expect(toneApplies == 2)

        // Appearance flip invalidates resolved tone color.
        label.appearance = NSAppearance(named: .darkAqua)
        label.viewDidChangeEffectiveAppearance()
        #expect(toneApplies == 3)

        // Direct external textColor override clears cache so re-applying restores themed color.
        label.textColor = .systemRed
        label.tone = .secondary
        #expect(toneApplies == 4)
        #expect(label.textColor != .systemRed)
    }
}
