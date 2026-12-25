import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Each built-in density draws one row height for its tabs, its sidebar rows and its address bar: 24, 28, 30, 32 and
/// 36 pt. The address bar is a tab (Lucas 2026-12-04, 2026-12-05): a tab's height in both address bar layouts, and a
/// tab's corner at rest and on its open card. Every density keeps Default's roundness on its own heights (Lucas
/// 2026-11-14).
@MainActor @Suite(.serialized) struct DensityItemConsistencyTests {
    struct Expected {
        var omnibar: CGFloat, tab: CGFloat, row: CGFloat
        var cardRadius: CGFloat, tabRadius: CGFloat, rowRadius: CGFloat
    }

    nonisolated static let expected: [DensityPreset: Expected] = Dictionary(uniqueKeysWithValues:
        zip(DensityPreset.allCases, [24.0, 28, 30, 32, 36]).map { preset, row in
            let t = preset.scaleFactor
            func half(_ value: Double) -> Double { (value * 2).rounded() / 2 }
            // The bar is a tab tall, and its card takes the tab's corner.
            return (preset, Expected(omnibar: row, tab: row, row: row,
                                     cardRadius: half(9 * t), tabRadius: half(9 * t), rowRadius: half(9 * t)))
        })

    private func inDensity(_ preset: DensityPreset, _ body: () throws -> Void) rethrows {
        // Scoped, so the app-wide settings (and every other suite) are never touched.
        try OmnibarGlassAppearance.$scoped.withValue(OmnibarGlassAppearance()) {
            try DensityTokens.$scoped.withValue(preset.tokens) { try body() }
        }
    }

    @Test(arguments: DensityPreset.allCases)
    func omnibarTabAndRowTakeTheBrowsersHeights(preset: DensityPreset) throws {
        let want = try #require(Self.expected[preset])
        inDensity(preset) {
            #expect(OmnibarMetrics.current.barHeight == want.omnibar, "\(preset): omnibar \(OmnibarMetrics.current.barHeight)")
            #expect(Metrics.tabHeight == want.tab, "\(preset): tab \(Metrics.tabHeight)")
            #expect(SidebarRowTokens.current.listRowHeight == want.row, "\(preset): row fill \(SidebarRowTokens.current.listRowHeight)")
        }
    }

    @Test(arguments: DensityPreset.allCases)
    func omnibarTabAndRowTakeTheBrowsersCorners(preset: DensityPreset) throws {
        let want = try #require(Self.expected[preset])
        inDensity(preset) {
            let rest = OmnibarStyle.tabCornerRadius(height: OmnibarStyle.barHeight)
            #expect(rest == want.tabRadius, "\(preset): the bar at rest draws \(rest), a tab \(want.tabRadius)")
            #expect(OmnibarStyle.cardCornerRadius == want.cardRadius, "\(preset): dropdown radius \(OmnibarStyle.cardCornerRadius)")
            #expect(Metrics.tabCornerRadius == want.tabRadius, "\(preset): tab radius \(Metrics.tabCornerRadius)")
            #expect(SidebarRowTokens.current.listRowCornerRadius == want.rowRadius,
                    "\(preset): row radius \(SidebarRowTokens.current.listRowCornerRadius)")
            // The highlighted suggestion row is concentric with the card across its inset.
            #expect(abs(OmnibarStyle.rowCornerRadius - (OmnibarStyle.cardCornerRadius - OmnibarStyle.rowSideInset)) < 0.0001,
                    "\(preset): the highlighted row is not concentric")
        }
    }

    /// The omnibar's text fits its shorter bar: never clipped (`minimumBarHeight`), so equal height
    /// never costs a cut glyph.
    @Test(arguments: DensityPreset.allCases)
    func omnibarTextFitsTheSharedHeight(preset: DensityPreset) {
        inDensity(preset) {
            let metrics = OmnibarMetrics.current
            #expect(OmnibarMetrics.minimumBarHeight(fontSize: metrics.fontSize) <= metrics.barHeight,
                    "\(preset): \(metrics.fontSize) pt text in a \(metrics.barHeight) pt bar")
        }
    }
}
