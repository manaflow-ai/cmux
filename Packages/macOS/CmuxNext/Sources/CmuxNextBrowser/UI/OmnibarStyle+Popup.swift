import AppKit
import CmuxNextDesign

/// The suggestion popup's geometry and its row colors (lane C of the Chrome parity program; the bar's own values stay in
/// `OmnibarStyle.swift`).
extension OmnibarStyle {
    // MARK: Popup

    /// The popup card is the bar grown downward: its top edge and sides are
    /// the bar's own (no outset), so it never reaches over the reload or
    /// extension buttons (`barMargin` stays clear on each side) or up into
    /// the tab strip, and its corners are the bar's corners (the look's
    /// radius, 8 pt by default), so the open bar and card are one shape.
    /// Helium's popup roundness, extrapolated on the row's height: 8.5 pt on its 19.5 pt rows (Lucas 2026-11-14:
    /// "extrapolate helium's roundness"), unless the glass look sets its own radius.
    static var cardCornerRadius: CGFloat {
        guard OmnibarGlassLook.current.cornerRadius == nil else { return OmnibarGlassLook.current.resolvedCornerRadius(barHeight: barHeight) }
        if let radius = token("omnibarPopupCornerRadius") { return radius }
        // Helium's 12 on its 28 pt rows, at every row height.
        if isBrowserDensity { return (rowHeight * 12 / 28).rounded() }
        return min((rowHeight * 17 / 39).rounded(), barHeight / 2)
    }
    /// How far the open card reaches above the bar and past its sides: the density's `omnibarPopupTopOutset` and
    /// `omnibarPopupSideOutset` (Helium's RoundedOmniboxResultsFrame: 3 above, up to the tabs, and 7 each side), else 0.
    /// How far the open card reaches above `bar`: up to the tab pills' bottom edge, measured from the bar's place in its
    /// window, so the card touches the tab above it as Helium's does at every density and in every pane (Lucas
    /// 2026-11-14: "it should be directly connected to the tab when typing"). The strip's room under its pills, then the
    /// toolbar's own top padding; a top-row strip evens its pills between the window's top edge and its bottom
    /// (`TabStripView.computeTabTop`), so its room under them follows from where the strip sits in the window.
    /// Only a horizontal tab strip right above the toolbar has tabs to reach: with the tabs at the bottom, vertical, or
    /// under the toolbar, the bar heads its pane and the card stays at its top edge (0).
    /// The card reaches only a strip the bar's pane shows right above it (``ToolbarEdgeHosting/meetsTabStrip``): a popup
    /// window's row has none, and its card would reach into the title bar.
    @MainActor static func cardTopOutset(bar: NSView) -> CGFloat {
        let design = DesignSettings.shared
        guard design.tabBarPosition == .top, !design.verticalTabs, design.tabBarOrder == .aboveToolbar, meetsTabStrip(bar) else { return 0 }
        let scale = bar.window?.backingScaleFactor ?? 2
        let chrome = PaneChromeMetrics.current
        let toolbarPadding = barTop(scale: scale)
        // A strip lays out at its resolved height (`PaneChromeMetrics.resolvedStripHeight`), its pills the tab gap above
        // its bottom.
        let stripHeight = chrome.resolvedStripHeight(scale: scale)
        var underPills = chrome.tabGap(scale: scale)
        if let window = bar.window, let content = window.contentView, WindowTitlebar.topRowEvensPillGaps(in: window) {
            let barRect = bar.convert(bar.bounds, to: nil)
            let strip = CGRect(x: barRect.minX, y: barRect.maxY + toolbarPadding, width: barRect.width, height: stripHeight)
            if WindowTitlebar.isInTopRow(strip, in: window) {
                let tab = min(chrome.tabHeight, stripHeight)
                let row = PaneChromeMetrics(stripHeight: stripHeight, tabHeight: tab, panePadding: 0)
                let stripTop = content.bounds.maxY - strip.maxY
                underPills = max(0, stripHeight - row.pillTop(stripTop: stripTop, rim: WindowTitlebar.topRowRim(in: window), scale: scale) - tab)
            }
        }
        return underPills + toolbarPadding
    }
    /// Whether `bar` sits in an omnibar row its pane shows right under its tab strip: the nearest
    /// ``ToolbarEdgeHosting`` view around it says (the browser chrome, a page tab with a native bar); false with none.
    @MainActor static func meetsTabStrip(_ bar: NSView) -> Bool {
        var view = bar.superview
        while let current = view {
            if let host = current as? any ToolbarEdgeHosting { return host.meetsTabStrip }
            view = current.superview
        }
        return false
    }
    /// The card's reach past each side of the bar: the density's `omnibarPopupSideOutset` (Helium's 7 on its 28 pt bar),
    /// else Helium's ratio on this bar.
    static var cardSideOutset: CGFloat { token("omnibarPopupSideOutset") ?? (barHeight * 7 / 28).rounded() }
    /// Rows: bar height, touching as Chrome's do, inset so their corner is concentric with the card's, and Chrome's
    /// 11 pt on 30 under the last row.
    /// A density's `omnibarPopupRowGap` and `omnibarPopupBottomPadding` set them instead (Helium: 2 above each row, 4
    /// under the last); rows inset so their corner is concentric with the card's (4 at Default).
    /// A density's `omnibarPopupRowHeight` (Chrome's 40 pt rows under its 34 pt bar) sets it, unless the person set the
    /// bar's height (`browser.omnibar.height`): then the rows are the bar's height.
    static var rowHeight: CGFloat {
        guard OmnibarGlassAppearance.current.height == nil, let row = token("omnibarPopupRowHeight") else { return barHeight }
        return max(row, barHeight)
    }
    static var rowSideInset: CGFloat { max(edgeInset, cardCornerRadius - rowCornerRadius) }
    static var rowGap: CGFloat { token("omnibarPopupRowGap") ?? 0 }
    /// Under the last row: the row's side inset, so its bottom corners stay concentric with the card's (Lucas 2026-11-16:
    /// "concentric corners on the search across all densities").
    static var cardBottomPadding: CGFloat { rowSideInset }
    /// The highlighted row's corner: a tab's on the row's height (8 on 30), the ratio Helium's rows draw.
    /// At a browser density, Helium's 8 on its 28 pt rows at every row height, so the row stays concentric with the
    /// card across ``rowSideInset``.
    static var rowCornerRadius: CGFloat {
        token("omnibarPopupRowCornerRadius")
            ?? (isBrowserDensity ? (rowHeight * 8 / 28).rounded() : Metrics.chromeRowCornerRadius(height: rowHeight))
    }
    static var rowDetailFont: NSFont { font }

    // MARK: Popup colors

    /// The highlighted row: the theme's accent selection when it names one,
    /// else a neutral step tuned to the bar (`AddressBarSurface`).
    static var rowSelectedFill: NSColor { Palette.selectionIsAccent ? Palette.selectionFill : Palette.addressBar.rowSelected.nsColor } // theme-scoped
    /// The suggestion rows' glyphs, on the card: Chrome's results-icon tone, the theme's primary text at 83%.
    static var resultsIcon: NSColor { Palette.textPrimary.withAlphaComponent(Palette.textPrimary.alphaComponent * 0.83) } // theme-scoped
}
