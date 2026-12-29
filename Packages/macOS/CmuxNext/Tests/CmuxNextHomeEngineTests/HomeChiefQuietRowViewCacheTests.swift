import AppKit
import CmuxNextDesign
@testable import CmuxNextHomeEngine
import Testing

@MainActor
@Suite struct HomeChiefQuietRowViewCacheTests {
    @Test func hairlineAndQuietRowCacheThemeAcrossLifecyclePassesAndInvalidateOnAppearanceFlip() {
        _ = NSApplication.shared
        let hairline = HomeChiefHairlineView()
        hairline.appearance = NSAppearance(named: .aqua)
        var hairlineApplies = 0
        hairline.onApplyTheme = { hairlineApplies += 1 }

        hairline.viewDidChangeEffectiveAppearance()
        let baselineHairline = hairlineApplies
        hairline.needsDisplay = false
        hairline.viewDidChangeEffectiveAppearance()
        #expect(hairline.needsDisplay)
        hairline.needsDisplay = false
        hairline.viewDidMoveToWindow()
        #expect(hairline.needsDisplay)
        #expect(hairlineApplies == baselineHairline)

        hairline.appearance = NSAppearance(named: .darkAqua)
        hairline.viewDidChangeEffectiveAppearance()
        #expect(hairlineApplies == baselineHairline + 1)

        let row = HomeChiefQuietRowView(title: "Model", control: NSView())
        row.appearance = NSAppearance(named: .aqua)
        var rowApplies = 0
        row.onApplyTheme = { rowApplies += 1 }

        row.viewDidChangeEffectiveAppearance()
        let baselineRow = rowApplies
        row.showsHoverFill = true
        row.needsDisplay = false
        row.viewDidChangeEffectiveAppearance()
        #expect(row.needsDisplay)
        row.needsDisplay = false
        row.viewDidMoveToWindow()
        #expect(row.needsDisplay)
        #expect(rowApplies == baselineRow)
    }
}
