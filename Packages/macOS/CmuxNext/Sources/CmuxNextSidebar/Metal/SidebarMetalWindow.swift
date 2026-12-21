import AppKit

/// The layout rows the Metal list holds: the ones within `reach` viewports of the visible rows, not every row of the
/// layout. The rows above stand in its top inset and the rows below in its bottom inset, so every held row is at the y
/// the layout gives it and the scroll range is the list's.
///
/// A whole-list snapshot cost the list's length on every change: carrying a row through 5,000 rebuilt 5,000 Metal rows
/// and every group's line each frame (main thread 17.8 ms per frame at p95, against 1.7 ms for today's views; the list
/// bench's n5000 drag on cmux23). A held window costs the rows near the screen, as today's realized views do.
nonisolated struct SidebarMetalWindow: Equatable, Sendable {
    /// Viewports of rows held past each edge of the visible ones.
    static let reach: CGFloat = 2
    /// How near (viewports) the visible rows may come to an edge of the held ones before they are held again around the
    /// visible rows; an edge that is the list's own end never moves.
    static let margin: CGFloat = 0.5

    /// The held layout rows (indices into `SidebarLayout.rows`).
    var rows: Range<Int>
    /// Where the first held row starts (list coordinates).
    var top: CGFloat
    /// Where the last held row's slot ends: the next row's top, or the layout's end.
    var bottom: CGFloat

    /// The rows within `reach` viewports of `visible` (list coordinates); every row when there is no visible height
    /// (no clip yet, a page that never scrolls).
    static func around(_ visible: NSRect?, in layout: SidebarLayout) -> SidebarMetalWindow {
        let rows = layout.rows
        guard !rows.isEmpty else { return SidebarMetalWindow(rows: 0..<0, top: 0, bottom: 0) }
        var held = 0..<rows.count
        if let visible, visible.height > 0 {
            let pad = visible.height * reach
            let near = layout.rowIndices(from: visible.minY - pad, to: visible.maxY + pad)
            if !near.isEmpty { held = near }
        }
        let last = held.upperBound - 1
        let bottom = held.upperBound < rows.count ? rows[held.upperBound].y : max(layout.totalHeight, rows[last].y + rows[last].height)
        return SidebarMetalWindow(rows: held, top: rows[held.lowerBound].y, bottom: bottom)
    }

    /// Whether the rows held still reach past `visible` by `margin` viewports at each edge that is not the list's own
    /// end (`count` rows).
    func covers(_ visible: NSRect, count: Int) -> Bool {
        guard visible.height > 0 else { return true }
        let pad = visible.height * Self.margin
        let topHeld = rows.lowerBound == 0 || visible.minY - pad >= top
        let bottomHeld = rows.upperBound >= count || visible.maxY + pad <= bottom
        return topHeld && bottomHeld
    }
}
