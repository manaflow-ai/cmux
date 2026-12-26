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
        let ratio = rowPinInkRatio(at: rowPinSide(tokens: tokens, isActive: isActive))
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

    /// The image side a sidebar row's leading pin is measured at (`SidebarStyle.pinGlyphSide`): its title's icon size.
    private static func rowPinSide(tokens: DensityTokens, isActive: Bool) -> CGFloat {
        guard isActive else {
            return .iconRowSize(forLabelPointSize: tokens.tokens["sidebarTitleSize"].map { CGFloat($0) } ?? CGFloat(tokens.bodySize))
        }
        let title = tokens.tokens["sidebarTitleSize"] != nil ? Typography.sidebarTitle.pointSize : Typography.body.pointSize
        return .iconRowSize(forLabelPointSize: title + DesignSettings.shared.sidebarSections.textSize.textStep)
    }

    /// ``rowPinInkRatio(at:)`` by side: a look has one or two.
    @MainActor private static var rowPinInkRatios: [CGFloat: CGFloat] = [:]

    /// Ink extent of `.statePinned` (`.solid`) as a share of its `probe` pt image box, with the same alpha threshold
    /// (64/255) and aspect fit (`max(height, width / 1.25)`) as `SidebarGlyphInk` / `SidebarOpticalGlyph`. Measured at
    /// the side the row measures it: at one fixed side the tab's x came out up to 2 pt larger than the row's.
    @MainActor private static func rowPinInkRatio(at probe: CGFloat) -> CGFloat {
        if let kept = rowPinInkRatios[probe] { return kept }
        let measured = measuredRowPinInkRatio(at: probe)
        rowPinInkRatios[probe] = measured
        return measured
    }

    @MainActor private static func measuredRowPinInkRatio(at probe: CGFloat) -> CGFloat {
        let scale: CGFloat = 4
        let pixels = Int((probe * scale).rounded(.up))
        let image = NSImage.icon(.statePinned, size: probe, style: .solid)
        guard pixels > 0,
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return 1 }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = context.data else { return 1 }
        let bytes = data.bindMemory(to: UInt8.self, capacity: pixels * pixels * 4)
        var minX = pixels, minY = pixels, maxX = -1, maxY = -1
        for y in 0..<pixels {
            for x in 0..<pixels where bytes[(y * pixels + x) * 4 + 3] >= 64 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return 1 }
        let inkW = CGFloat(maxX - minX + 1) / scale
        let inkH = CGFloat(maxY - minY + 1) / scale
        let fitted = max(inkH, inkW / 1.25)
        return fitted > 0 ? fitted / probe : 1
    }
}
