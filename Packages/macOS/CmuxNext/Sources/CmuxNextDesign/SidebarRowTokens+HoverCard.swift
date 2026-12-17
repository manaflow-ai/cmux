public import CoreGraphics

extension SidebarRowTokens {
    /// The workspace hover card at this density (docs/cmux-next/derived-sizing.md): the rows' title and detail
    /// text, the rows' inset plus a `space1` around the content, an icon a step above the detail text, widths in
    /// titles (so a larger text size widens the card with its text), tab rows one row tall (two-line rows add the
    /// detail text) and the disclosure a row plus `space1`. At the compact app density, compact and default text:
    /// 8 pt padding, 13 pt icons, 12/10.5 pt text, 232 pt wide (304 at its widest), 24/34 pt tab rows and a 26 pt
    /// disclosure. The padding is whole points: a density scale (#44449) can make the inset fractional, and the card's
    /// header (Auto Layout) and its tab rows (frame laid) then snap a half point to different pixels.
    /// Sized from ``band``, so at Expanded the card is Comfortable's, like the pinned rows that open it: cmux-design-core's
    /// `tokens.chrome_sidebar_hover_card` (tokens/chrome/sidebar_row.rs).
    public var hoverCard: SidebarHoverCardMetrics {
        let fallback = SidebarHoverCardMetrics(
            padding: 0, iconSide: 0, titleSize: titleSize, captionSize: captionSize, width: 0, maxWidth: 0, minWidth: 0, logWidth: 0,
            sidebarReach: 0, timelineMaxHeight: 0, logMaxHeight: 0, tabRowHeight: rowHeight, tabRowHeightTwoLines: rowHeight,
            disclosureHeight: rowHeight)
        let request = ask()
        if let cache { return cache.value("tokens.chrome_sidebar_hover_card", request, else: fallback) }
        return DesignCore.value("tokens.chrome_sidebar_hover_card", request, else: fallback)
    }
}
