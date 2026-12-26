public import AppKit
import CmuxNextDesignTokens
import CmuxNextIcons

/// Shared geometry for a row's close button (✕), matching the sidebar workspace row's `SidebarIconButton.rowClose`:
/// a square `2/3` of the row height (`rowControlSize`), an icon-pack `.actionClose` glyph optically sized to the
/// row's symbol scale (`rowCloseGlyphSide`), and the button's proportional continuous corner
/// (`Metrics.buttonCornerRadius(proportionalTo:)`).
public extension Metrics {
    /// Square hover and hit box of a row's close button: two thirds of `rowHeight` (20 pt on a 30 pt Default row,
    /// matching `SidebarStyle.controlSize`).
    static func rowControlSize(rowHeight: CGFloat = chromeRowHeight) -> CGFloat {
        rowHeight * 2 / 3
    }

    /// Even trailing inset of the close button inside a pill `rowHeight` tall, matching its top and bottom padding
    /// and centering the ✕ at `rowHeight / 2` (mirroring the leading icon and trailing status mark).
    static func rowCloseTrailingInset(rowHeight: CGFloat = tabHeight) -> CGFloat {
        (rowHeight - rowControlSize(rowHeight: rowHeight)) / 2
    }

    /// The button's proportional continuous corner for a `side` square in `tokens` on a `rowHeight` tall row.
    /// Avoids binding a task-local outside `TaskLocal+InTask` while matching `buttonCornerRadius(proportionalTo:)`.
    static func rowCloseCornerRadius(side: CGFloat, tokens: DensityTokens = Metrics.tokens, rowHeight: CGFloat) -> CGFloat {
        if tokens == Metrics.tokens {
            return buttonCornerRadius(proportionalTo: side)
        }
        let cornerSet = DesignSettings.shared.paneChrome.cornerRadius != nil
            || MetricTunables.densityPaneCornerRadius.explicitValue != nil
            || tokens.tokens["densityPaneCornerRadius"] != nil
        let radius = cornerSet
            ? buttonCornerRadius
            : (tokens.tokens["tabCornerRadius"].map { CGFloat($0) } ?? chromeRowCornerRadius(height: rowHeight))
        return Metrics.memo.rules.answer(ButtonCornerRule(buttonCornerRadius: radius, proportionalTo: side,
                                                          cornerRadiusIsSet: cornerSet))
    }

    /// The icon-pack image side of a row's close ✕ for `tokens` on a `rowHeight` tall row: the same optical scale
    /// as a sidebar workspace row's controls (`SidebarStyle.rowSymbolSide`), clamped to `iconFloor...controlSide`
    /// on the half-point grid.
    @MainActor static func rowCloseGlyphSide(tokens: DensityTokens = Metrics.tokens, rowHeight: CGFloat? = nil) -> CGFloat {
        let isActive = tokens == Metrics.tokens
        let row = rowHeight ?? (isActive ? chromeRowHeight : (tokens.tokens["browserRowHeight"].map { CGFloat($0) } ?? chromeRowHeight))
        let controlSide = rowControlSize(rowHeight: row)
        let optical = isActive ? activeRowGlyphOpticalSide(tokens: tokens) : presetRowGlyphOpticalSide(tokens: tokens)
        let ratio = RowPinInk.share(at: RowPinInk.side(tokens: tokens, isActive: isActive))
        let side = ratio > 0 ? optical / ratio : optical
        return min(controlSide, max(.iconFloor, (side * 2).rounded() / 2))
    }

    /// Optical glyph side for the live density, following `sidebar.density`, `sidebar.textSize`, and Interface Size
    /// identically to `SidebarRowTuning.glyphSize`.
    private static func activeRowGlyphOpticalSide(tokens: DensityTokens) -> CGFloat {
        let sections = DesignSettings.shared.sidebarSections
        let isComfortable = sections.density == .comfortable
        let baseTitle = tokens.tokens["sidebarTitleSize"] != nil ? Typography.sidebarTitle.pointSize : Typography.body.pointSize
        let atDefaults = CGFloat.iconRowSize(forLabelPointSize: baseTitle)
        let kindGlyph = CGFloat.iconRowSize(forLabelPointSize: baseTitle + sections.textSize.textStep)
        if let side = densityToken("sidebarIconColumn") {
            let iconBox = side + (isComfortable ? space2 : 0) + sections.textSize.glyphStep
            let column = max(isComfortable ? LayoutGrid.iconBoxComfortable : LayoutGrid.iconBox, iconBox)
            let faviconSide = (kindGlyph * (column / max(1, side))).rounded()
            let ink = densityToken("sidebarGlyphInk") ?? tabIconSize * 11 / 16
            return (ink * faviconSide / max(1, atDefaults) * 2).rounded() / 2
        }
        let iconBox = smallIconSize + sections.textSize.glyphStep + space2
        let column = max(isComfortable ? LayoutGrid.iconBoxComfortable : LayoutGrid.iconBox, iconBox)
        let faviconSide = (kindGlyph * (column / max(1, iconBox))).rounded()
        return (iconSize * faviconSide / max(1, atDefaults)).rounded()
    }

    /// Optical glyph side for a non-active density preset (e.g. Debug Settings / Density Playground defaults).
    private static func presetRowGlyphOpticalSide(tokens: DensityTokens) -> CGFloat {
        let icon = tokens.resolve(compact: 14, comfortable: 16, token: "iconSize")
        guard tokens.tokens["sidebarIconColumn"] != nil else { return icon.rounded() }
        let tabIcon = tokens.tokens["tabIconSize"].map { CGFloat($0) } ?? icon
        let ink = tokens.tokens["sidebarGlyphInk"].map { CGFloat($0) } ?? tabIcon * 11 / 16
        return (ink * 2).rounded() / 2
    }
}
