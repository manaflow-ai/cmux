import AppKit
import CmuxNextDesign
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

/// The palette takes Yab's field (outputs/2026-12-07-command-palette/yab-palette-spec.md, Raycast's proportions):
/// the card's corner is 26, the selected row's highlight 10 (continuous) inside the 8 pt list inset, the same inset
/// above the first row and below the last, and a key plate's corner 5. Default draws those numbers; every density
/// draws them times its one size factor, as drawn.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct PaletteTabCornerTests {
    @Test(arguments: DensityPreset.allCases)
    func selectedRowAndCardTakeYabsCorners(preset: DensityPreset) {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = preset.tokens
        let factor = PaletteLayout.sizeScale
        let inset = PaletteLayout.listInset
        #expect(inset == (PaletteLayout.Spec.inset * factor).rounded(), "\(preset): the list inset is \(inset) pt")

        let content = PaletteContentView(model: PaletteModel(persistence: nil))
        content.frame = NSRect(origin: .zero, size: PaletteLayout.windowSize)
        content.layoutSubtreeIfNeeded()

        let row = PaletteTableRowView(frame: NSRect(x: 0, y: 0, width: PaletteLayout.width, height: PaletteLayout.rowHeight))
        row.layout()
        let card = PaletteLayout.corner(PaletteLayout.Spec.cornerRadius)
        let rowCorner = Metrics.cornerRadius(nestedIn: card, inset: inset,
                                             size: CGSize(width: PaletteLayout.listWidth - inset * 2, height: PaletteLayout.rowHeight))
        #expect(row.fill.cornerRadius == rowCorner, "\(preset): the selected row is \(row.fill.cornerRadius) pt, concentric \(rowCorner) pt")
        #expect(row.fill.cornerCurve == .continuous, "\(preset): the selected row's corner is continuous")

        // The same gap on every side of the rows: left and right of a row's fill, above the first and below the last.
        #expect(row.fill.frame.minX == inset && row.bounds.maxX - row.fill.frame.maxX == inset,
                "\(preset): the row's fill sits \(row.fill.frame.minX) pt in, the list's inset is \(inset) pt")
        // The list runs up under the field (it scrolls and blurs there): the first row starts the inset below the field.
        #expect(content.listUnderField > 0 && content.listContentInsets.top == content.listUnderField + inset && content.listContentInsets.bottom == inset,
                "\(preset): rows sit \(content.listContentInsets) from the list's edges, \(inset) pt at the sides")
        // The thumb's track starts with the rows (AppKit insets it by the content inset): no scroller inset adds the field
        // a second time.
        #expect(content.listScrollerInsets.top == 0, "\(preset): the scroller is inset \(content.listScrollerInsets.top) pt more than the rows")

        #expect(content.glass.cornerRadius == card, "\(preset): the card is \(content.glass.cornerRadius) pt, the spec's \(card) pt")
        #expect(PaletteLayout.scopeChipCornerRadius() == Metrics.cornerRadius(nestedIn: card, inset: PaletteLayout.scopeChipInset),
                "\(preset): the scope chip corner is concentric with the card")
        #expect(PaletteLayout.tileCornerRadius == Metrics.cornerRadius(nestedIn: rowCorner, inset: PaletteLayout.tileInset,
                                                                       size: CGSize(width: PaletteLayout.iconBox, height: PaletteLayout.iconBox)),
                "\(preset): the icon tile corner is concentric with the row highlight")
        #expect(PaletteLayout.actionsMenuRowCornerRadius == Metrics.cornerRadius(nestedIn: PaletteLayout.actionsMenuCornerRadius, inset: inset),
                "\(preset): the actions menu row corner is concentric with the actions panel")

        #expect(PaletteLayout.keycapCornerRadius == PaletteLayout.corner(PaletteLayout.Spec.keyCornerRadius),
                "\(preset): a key plate's corner is not the spec's")
    }

    /// At Default the palette draws the spec's numbers exactly.
    @Test func defaultDrawsTheSpecsNumbers() {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = DensityPreset.cozy.tokens
        guard PaletteLayout.sizeScale == 1, PaletteLayout.typeScale == 1 else { return }
        #expect(PaletteLayout.listWidth == 750)
        #expect(PaletteLayout.searchHeight == 55)
        #expect(PaletteLayout.bodyHeight == 417)
        #expect(PaletteLayout.height == 472)
        #expect(PaletteLayout.footerHeight == 50)
        #expect(PaletteLayout.rowHeight == 38)
        #expect(PaletteLayout.cornerRadius == 26)
        #expect(PaletteLayout.rowCornerRadius == 18)
        #expect(PaletteLayout.scopeChipCornerRadius() == 18)
        #expect(PaletteLayout.tileCornerRadius == 10)
        #expect(PaletteLayout.actionsMenuRowCornerRadius == 10)
        #expect(PaletteLayout.gutter == 16 && PaletteLayout.iconBox == 22 && PaletteLayout.iconGap == 12)
        #expect(PaletteLayout.keycapSize == 20 && PaletteLayout.keycapCornerRadius == 5 && PaletteLayout.keycapGap == 2)
        #expect(PaletteLayout.footPillHeight == 36 && PaletteLayout.footPillPadding == 4 && PaletteLayout.footInset == 8)
        #expect(PaletteLayout.actionsMenuWidth == 350 && PaletteLayout.actionsMenuCornerRadius == 18)
        #expect(PaletteLayout.actionsMenuRowHeight == 36 && PaletteLayout.actionsMenuSearchHeight == 48)
        #expect(PaletteLayout.fieldFont.pointSize == 18 && PaletteLayout.rowFont.pointSize == 13.5 && PaletteLayout.headerFont.pointSize == 12)
    }
}
