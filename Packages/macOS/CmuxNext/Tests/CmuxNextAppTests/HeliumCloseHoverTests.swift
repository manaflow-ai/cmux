import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// The close button on horizontal tabs and screen bars matches the sidebar workspace row's close button
/// (`SidebarIconButton.rowClose` + `ChromeHover`): icon-pack `.actionClose` glyph tinted `Palette.textSecondary` at
/// rest and `Palette.textPrimary` on hover/press, over `Palette.hoverFill` (hover) and `Palette.pressedFill` (pressed)
/// with a continuous proportional corner.
@MainActor @Suite(.serialized, .closesItsWindows) struct HeliumCloseHoverTests {
    nonisolated static let presets: [DensityPreset] = [.compact, .cozy, .comfortable, .spacious]

    private func components(_ color: CGColor?) -> [CGFloat] {
        guard let color, let srgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
              let parts = srgb.components, parts.count == 4 else { return [] }
        return parts
    }

    private func verifyStrip(_ strip: TabStripView, preset: DensityPreset, kind: String) throws {
        for id in ["tab0", "tab1"] {
            let cell = try #require(strip.cells[TabID(id)])
            cell.isHovered = true
            let close = try #require(cell.closeBackgroundLayer, "\(preset) \(kind) \(id): the hovered tab shows its x")
            let glyph = try #require(cell.closeGlyphLayer)
            #expect(glyph.contents != nil, "\(preset) \(kind) \(id): draws icon-pack action.close glyph")
            #expect(close.cornerCurve == .continuous)
            let (secondary, primary, hoverFill, pressedFill): ([CGFloat], [CGFloat], [CGFloat], [CGFloat]) = cell.themeScope.perform {
                (components(Palette.textSecondary.cgColor), components(Palette.textPrimary.cgColor),
                 components(Palette.hoverFill.cgColor), components(Palette.pressedFill.cgColor))
            }
            #expect(components(cell.closeGlyphTint?.cgColor) == secondary, "\(preset) \(kind) \(id): rest tint matches workspace row")
            #expect((close.backgroundColor?.alpha ?? 0) == 0, "\(preset) \(kind) \(id): no background fill at rest")

            cell.isCloseHovered = true
            #expect(components(close.backgroundColor) == hoverFill, "\(preset) \(kind) \(id): hover fill matches ChromeHover")
            #expect(components(cell.closeGlyphTint?.cgColor) == primary, "\(preset) \(kind) \(id): hover tint matches workspace row")

            cell.isClosePressed = true
            #expect(components(close.backgroundColor) == pressedFill, "\(preset) \(kind) \(id): pressed fill matches ChromeHover")
            #expect(components(cell.closeGlyphTint?.cgColor) == primary, "\(preset) \(kind) \(id): pressed tint matches workspace row")

            cell.isClosePressed = false
            cell.isCloseHovered = false
            cell.isHovered = false
        }
    }

    @Test(arguments: presets)
    func theHoverMatchesWorkspaceRowClose(_ preset: DensityPreset) throws {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = preset.tokens
        let scene = TabConcentricCornerTests.scene()
        defer { scene.window.close() }
        try verifyStrip(scene.strip, preset: preset, kind: "tabs")

        let screenModel = TabStripModel(
            tabs: [TabItem(id: TabID("tab0"), title: "Screen 1"), TabItem(id: TabID("tab1"), title: "Screen 2")],
            selectedID: TabID("tab0")
        )
        let screenStrip = TabStripView(model: screenModel, isPaneTabRow: false)
        screenStrip.frame = CGRect(x: 0, y: 0, width: 600, height: Metrics.tabStripHeight)
        screenStrip.sync(fromModel: true, animating: false)
        screenStrip.layoutSubtreeIfNeeded()
        try verifyStrip(screenStrip, preset: preset, kind: "screens")
    }
}
