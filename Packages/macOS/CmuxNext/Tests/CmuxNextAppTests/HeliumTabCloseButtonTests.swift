import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CoreGraphics
import Testing

/// Horizontal tab and screen close buttons match the sidebar workspace row's close button (`SidebarIconButton.rowClose`):
/// the `controlSize` square (`2/3` of the row height), the proportional continuous corner
/// (`Metrics.buttonCornerRadius(proportionalTo:)`), the icon-pack glyph at `SidebarStyle.rowSymbolSide`, and even
/// trailing padding inside the tab pill at every density.
@MainActor @Suite(.serialized) struct HeliumTabCloseButtonTests {
    nonisolated static let presets = DensityPreset.allCases

    private func withDensity(_ preset: DensityPreset, sidebarDensity: SidebarDensity = .compact,
                             textSize: SidebarTextSize = .standard, _ body: (TabStripMetrics, CGFloat) -> Void) {
        let design = DesignSettings.shared
        let saved = (design.densityTokens, design.sidebarSections.density, design.sidebarSections.textSize)
        defer { (design.densityTokens, design.sidebarSections.density, design.sidebarSections.textSize) = saved }
        design.densityTokens = preset.tokens
        design.sidebarSections.density = sidebarDensity
        design.sidebarSections.textSize = textSize
        body(TabStripMetrics.standard, Metrics.tabHeight)
    }

    /// Horizontal tab close geometry matches the workspace row close button at every density and sidebar setting.
    @Test(arguments: presets)
    func theXMatchesWorkspaceRowCloseMetrics(_ preset: DensityPreset) {
        for (density, text) in [(SidebarDensity.compact, SidebarTextSize.standard), (.comfortable, .large)] {
            withDensity(preset, sidebarDensity: density, textSize: text) { m, row in
                let expectedSide = SidebarStyle.controlSize
                let expectedCorner = Metrics.buttonCornerRadius(proportionalTo: expectedSide)
                let expectedGlyph = SidebarStyle.rowSymbolSide
                let expectedTrailing = (row - expectedSide) / 2
                #expect(abs(m.closeButtonSize - expectedSide) < 0.01, "\(preset)/\(density)/\(text): square \(m.closeButtonSize), workspace row \(expectedSide)")
                #expect(abs(m.closePlateSide - expectedSide) < 0.01, "\(preset)/\(density)/\(text): plate \(m.closePlateSide), workspace row \(expectedSide)")
                #expect(abs(m.closeCornerRadius - expectedCorner) < 0.01, "\(preset)/\(density)/\(text): corner \(m.closeCornerRadius), workspace row \(expectedCorner)")
                #expect(abs(m.closeGlyphSize - expectedGlyph) <= 0.5, "\(preset)/\(density)/\(text): glyph \(m.closeGlyphSize), workspace row \(expectedGlyph)")
                #expect(abs(m.contentTrailingInset - expectedTrailing) < 0.01, "\(preset)/\(density)/\(text): trailing \(m.contentTrailingInset), expected \(expectedTrailing)")
            }
        }
    }

    /// Default (30 pt row): 20 pt square with its proportional corner and 5 pt even trailing padding.
    @Test func theDefaultX() {
        withDensity(.cozy) { m, row in
            #expect(row == 30)
            #expect(m.closeButtonSize == 20 && m.closePlateSide == 20 && m.contentTrailingInset == 5)
            #expect(m.closeCornerRadius == Metrics.buttonCornerRadius(proportionalTo: 20))
        }
    }

    /// The click target keeps Apple's 20 x 20 pt minimum around the x.
    @Test(arguments: presets)
    func theClickTargetStaysTwentyPoints(_ preset: DensityPreset) {
        withDensity(preset) { m, _ in
            let drawn = CGRect(x: 100, y: 5, width: m.closeButtonSize, height: m.closeButtonSize)
            let hit = m.closeHitRect(drawn)
            #expect(hit.width >= 20 && hit.height >= 20, "\(preset): hit \(hit.size)")
            #expect(hit.midX == drawn.midX && hit.midY == drawn.midY)
        }
    }
}
