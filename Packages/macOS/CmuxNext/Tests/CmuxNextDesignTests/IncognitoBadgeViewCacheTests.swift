import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct IncognitoBadgeViewCacheTests {
    @Test func cachesCompactIconAndResolvedColorsAndInvalidatesOnAppearanceChange() {
        let badge = IncognitoBadgeView(title: "Incognito", help: "Incognito window")
        var iconResolutions = 0
        var colorApplies = 0
        badge.resolveCompactIcon = { side in
            iconResolutions += 1
            return NSImage(size: NSSize(width: side, height: side))
        }
        badge.onApplyColors = { colorApplies += 1 }
        badge.appearance = NSAppearance(named: .aqua)

        badge.setFrameSize(NSSize(width: 24, height: 24))
        badge.layoutSubtreeIfNeeded()
        badge.layoutSubtreeIfNeeded()
        #expect(iconResolutions == 1)

        badge.applyColors()
        let afterAqua = colorApplies
        badge.applyColors()
        #expect(colorApplies == afterAqua)

        badge.appearance = NSAppearance(named: .darkAqua)
        badge.applyColors()
        #expect(colorApplies > afterAqua)
    }
}
