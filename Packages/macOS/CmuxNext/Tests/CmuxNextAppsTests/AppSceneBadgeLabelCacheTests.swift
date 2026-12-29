import AppKit
import CmuxNextDesign
@testable import CmuxNextApps
import Testing

@MainActor
@Suite struct AppSceneBadgeLabelCacheTests {
    @Test func badgeLabelCachesNaturalSizeAndColorsAcrossRepeatConfigureLayoutAndAppearanceChecks() {
        _ = NSApplication.shared
        let badge = AppSceneBadgeLabel(frame: NSRect(x: 0, y: 0, width: 44, height: 18))
        badge.appearance = NSAppearance(named: .aqua)

        var sizeMeasures = 0
        badge.measureNaturalSize = { label in
            sizeMeasures += 1
            return label.naturalSize
        }
        var colorApplies = 0
        badge.onApplyColors = { colorApplies += 1 }

        badge.configure(text: "42", tone: .string("accent"))
        #expect(colorApplies == 1)

        // fittingSize + layout share one cached naturalSize measurement.
        _ = badge.fittingSize
        badge.layout()
        #expect(sizeMeasures == 1)

        // Repeat configure with identical text & tone is a no-op.
        badge.needsLayout = false
        badge.configure(text: "42", tone: .string("accent"))
        #expect(!badge.needsLayout)
        #expect(colorApplies == 1)
        _ = badge.fittingSize
        #expect(sizeMeasures == 1)

        // Text change invalidates measurement cache; appearance flip marks needsDisplay and invalidates color cache.
        badge.configure(text: "99", tone: .string("accent"))
        _ = badge.fittingSize
        #expect(sizeMeasures == 2)
        #expect(colorApplies == 1)

        badge.appearance = NSAppearance(named: .darkAqua)
        badge.needsDisplay = false
        badge.viewDidChangeEffectiveAppearance()
        #expect(badge.needsDisplay)
        #expect(colorApplies == 2)
    }
}
