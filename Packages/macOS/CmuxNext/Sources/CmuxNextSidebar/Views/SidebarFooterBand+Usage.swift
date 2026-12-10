import AppKit
import CmuxNextDesign

extension SidebarFooterBand {
    /// Places the plan usage readout (`host.usageView`) on the footer line after the profile avatar, `space2` from
    /// it, or `space1` after the Live marks (`leadMaxX`), centered on the avatar's line; at the footer's leading
    /// inset when the band shows no items (Leo 2026-12-10: "the bottom left i wanted the usage as an option"). It
    /// never reaches `searchMinX`: with no room it steps out of the line (zero frame). Returns its maxX in the
    /// sidebar's coordinates, or `leadMaxX` while it does not show (`sidebar.showUsage` off, `sidebar.noFade`, no
    /// usage, or no room), so the strip after it starts where it would have.
    func placeUsage(before searchMinX: CGFloat?, after leadMaxX: CGFloat?) -> CGFloat? {
        guard let host else { return leadMaxX }
        let view = host.usageView
        if view.superview !== host { host.addSubview(view) }
        let shows = host.showsUsage && view.hasContent
        SidebarHiddenState.apply(!shows, to: view)
        guard shows else {
            view.frame = .zero
            return leadMaxX
        }
        let size = view.fittingSize
        var x: CGFloat, midY: CGFloat
        if let row = bandFirstRow {
            (x, midY) = (row.itemsMaxX + Metrics.space2, row.frame.midY)
        } else {
            let footer = host.footer.frame
            (x, midY) = (Metrics.space4, footer.height > 0 ? footer.midY
                : host.bounds.maxY - SidebarStyle.bottomInset - Self.searchButtonSide / 2)
        }
        if let leadMaxX { x = leadMaxX + Metrics.space1 }
        let end = (searchMinX ?? host.bounds.width - Metrics.space4) - Metrics.space1
        guard x + size.width <= end else {
            view.frame = .zero
            return leadMaxX
        }
        view.frame = WindowTitlebar.alignedFrame(NSRect(x: x, y: midY - size.height / 2, width: size.width, height: size.height),
                                                 scale: host.window?.backingScaleFactor ?? 2)
        return view.frame.maxX
    }
}
