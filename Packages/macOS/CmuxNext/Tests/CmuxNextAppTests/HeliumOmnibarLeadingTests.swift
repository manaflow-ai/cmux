@testable import CmuxNextBrowser
import CmuxNextDesign
import CoreGraphics
import Testing

/// The address bar's leading column. It was Helium's (a 2 pt edge, the 25 pt icon view, a 5 pt gap, scaled by density).
/// The bar reads as a tab now, in both address bar layouts (Lucas 2026-12-04: "icon alignment with the new tab icon and
/// the search icon"): a tab's height, the tab icon's side as far from the bar's side as from its top (Lawrence 2026-12-06),
/// and the text one tab gap after the icon. Helium's spacing between the toolbar buttons and its edge inset stay.
@MainActor @Suite(.serialized) struct HeliumOmnibarLeadingTests {
    /// Each built-in's tab height and tab icon side.
    nonisolated static let tabs: [DensityPreset: (height: CGFloat, icon: CGFloat)] =
        [.ultraCompact: (24, 13), .compact: (28, 15), .cozy: (30, 16.5), .comfortable: (32, 18), .spacious: (36, 20)]

    @Test(arguments: DensityPreset.allCases)
    func everyDensityKeepsTheTabsColumn(preset: DensityPreset) throws {
        let tab = try #require(Self.tabs[preset])
        DensityTokens.$scoped.withValue(preset.tokens) {
            let t = CGFloat(preset.omnibarScaleFactor) // Default's omnibar spacing is Compact's
            func half(_ value: CGFloat) -> CGFloat { (value * 2).rounded() / 2 }
            let edge = half(2 * t)
            // The chip is the icon's hover plate: Helium's icon view, with a whole count of points around the icon.
            let view = min(half(25 * t), tab.height - 2 * edge)
            let chip = tab.icon + (view - tab.icon).rounded(.down), plate = (chip - tab.icon) / 2
            #expect(OmnibarStyle.barHeight == tab.height && Metrics.tabHeight == tab.height, "\(preset): the bar is \(OmnibarStyle.barHeight) pt")
            #expect(OmnibarStyle.iconSide == tab.icon && Metrics.tabIconSize == tab.icon, "\(preset): the icon is \(OmnibarStyle.iconSide) pt")
            #expect(OmnibarStyle.chipSize == chip, "\(preset): the chip is \(OmnibarStyle.chipSize) pt, want \(chip)")
            // As far from the bar's side as from its top (Lawrence 2026-12-06: "top and left padding must be identical").
            let inset = ((tab.height - tab.icon) / 2 * 2).rounded() / 2
            #expect(OmnibarStyle.chipLeading + plate == inset,
                    "\(preset): the icon starts \(OmnibarStyle.chipLeading + plate) pt in, \(inset) under the bar's top")
            #expect(abs(OmnibarStyle.textLeading + plate - PaneTabRowFieldRow.iconTitleGap) < 0.001,
                    "\(preset): the text starts \(OmnibarStyle.textLeading + plate) pt after the icon, a tab's title \(PaneTabRowFieldRow.iconTitleGap)")
            #expect(OmnibarStyle.textOrigin == OmnibarStyle.chipLeading + chip + OmnibarStyle.textLeading)
            #expect(OmnibarStyle.buttonSpacing == half(3 * t))
            #expect(OmnibarStyle.barMargin == 2 * half(3 * t))
            #expect(OmnibarStyle.edgeInset == edge)
        }
    }
}
