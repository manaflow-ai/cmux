import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor @Suite struct HomeChiefFormGroupCacheTests {
    @Test func cachesResolvedThemeAndHairlineLayoutPasses() {
        let group = HomeChiefFormGroup()
        let rowA = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        let rowB = NSView(frame: NSRect(x: 0, y: 36, width: 180, height: 24))
        group.add(rowA)
        group.add(rowB)
        group.frame = NSRect(x: 0, y: 0, width: 200, height: 80)

        var themeApplies = 0
        var hairlinePlaces = 0
        group.onApplyTheme = { themeApplies += 1 }
        group.onPlaceHairlines = { hairlinePlaces += 1 }
        group.appearance = NSAppearance(named: .aqua)

        group.viewDidChangeEffectiveAppearance()
        let afterAqua = themeApplies
        group.viewDidChangeEffectiveAppearance()
        #expect(themeApplies == afterAqua)

        group.layout()
        let afterFirstLayout = hairlinePlaces
        group.layout()
        #expect(hairlinePlaces == afterFirstLayout)

        group.appearance = NSAppearance(named: .darkAqua)
        group.viewDidChangeEffectiveAppearance()
        #expect(themeApplies > afterAqua)
        group.layout()
        #expect(hairlinePlaces > afterFirstLayout)
    }
}
