import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import Testing

@MainActor
@Suite struct HomeRecipientChipCacheTests {
    @Test func recipientChipCachesLabelSizeAndBackgroundAcrossLayoutAndAppearanceChecks() {
        _ = NSApplication.shared
        let chip = HomeRecipientChip(token: HomeRecipientToken(text: "alice@example.com", recipient: nil))
        chip.appearance = NSAppearance(named: .aqua)

        var sizeMeasures = 0
        chip.measureLabelSize = { label in
            sizeMeasures += 1
            return label.intrinsicContentSize
        }
        var colorApplies = 0
        chip.onApplyColors = { colorApplies += 1 }

        // preferredWidth + layout share one cached intrinsicContentSize measurement.
        let width = chip.preferredWidth
        chip.frame = NSRect(x: 0, y: 0, width: width, height: HomeRecipientChip.height)
        chip.layout()
        _ = chip.preferredWidth
        #expect(sizeMeasures == 1)

        // Font change invalidates cached label size.
        chip.label.font = NSFont.systemFont(ofSize: 16)
        _ = chip.preferredWidth
        #expect(sizeMeasures == 2)

        // Background color skips redundant writes at unchanged selection & appearance.
        chip.applyColors()
        let baselineColors = colorApplies
        chip.needsDisplay = false
        chip.viewDidChangeEffectiveAppearance()
        #expect(chip.needsDisplay)
        chip.needsDisplay = false
        chip.viewDidMoveToWindow()
        #expect(chip.needsDisplay)
        #expect(colorApplies == baselineColors)

        // Selection toggle and appearance flip invalidate background color cache.
        chip.isSelected = true
        #expect(colorApplies == baselineColors + 1)

        chip.appearance = NSAppearance(named: .darkAqua)
        chip.viewDidChangeEffectiveAppearance()
        #expect(colorApplies == baselineColors + 2)
    }
}
