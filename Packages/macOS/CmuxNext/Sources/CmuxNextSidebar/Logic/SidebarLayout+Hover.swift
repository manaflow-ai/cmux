public import CoreGraphics

/// Which row the pointer hovers. From rest, a row with hover controls (a
/// workspace row) takes the hover only inside its hover pill, a hit
/// shape inside the drawn fill (nothing draws it): the row's frame inset by
/// `inset` top and bottom, with corners rounded by `cornerRadius` (Leo
/// 2026-10-19). Once a row is hovered, the hover follows the pointer: inside
/// another row's drawn frame that row takes it at once, so the old row never
/// stays lit under a pointer on the next one (Leo 2026-10-20: "hover must
/// follow the pointer instantly ... only one row hovered at a time"). Only the
/// gap between rows keeps the row hovered now, so a sweep down or up the list
/// never drops it between rows (#20315). The margin beside a row hovers nothing.
/// Other rows (headers, empty sections, blocks) hover on their whole tile.
extension SidebarLayout {
    /// Main actor: `frame` is the list view's own `frame(for:)`, the fill the row draws. The hit shape starts at
    /// its left edge and ends `trailingInset` before its right one, so a pointer leaving to the right lets go
    /// of the row early (Leo 2026-10-21: "you trim off the right side of it").
    @MainActor func hoverRow(
        at point: CGPoint, current: SidebarRowKey?, frame: (SidebarRow) -> CGRect,
        cornerRadius: CGFloat, inset: CGFloat, trailingInset: CGFloat = 0
    ) -> SidebarRow? {
        if let row = row(at: point.y) {
            guard row.key.hasHoverPill else { return row }
            let fill = Self.trimmed(frame(row), trailing: trailingInset)
            if Self.pill(fill, inset: inset, cornerRadius: cornerRadius, contains: point) { return row }
            // A pointer moving off the hovered row onto another row's fill: that row, at once.
            if let current, current != row.key, fill.contains(point) { return row }
        }
        guard let current, let held = row(for: current), held.key.hasHoverPill else { return nil }
        let band = Self.trimmed(frame(held), trailing: trailingInset)
        let reach = rowSpacing + inset
        guard point.x >= band.minX, point.x < band.maxX,
              point.y >= band.minY - reach, point.y < band.maxY + reach else { return nil }
        return held
    }

    /// `rect` without its last `trailing` points.
    private static func trimmed(_ rect: CGRect, trailing: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: rect.minY, width: max(0, rect.width - max(0, trailing)), height: rect.height)
    }

    /// `rect` inset by `inset` top and bottom, with corners rounded by `cornerRadius`, contains `point`.
    static func pill(_ rect: CGRect, inset: CGFloat, cornerRadius: CGFloat, contains point: CGPoint) -> Bool {
        let pill = rect.insetBy(dx: 0, dy: inset)
        guard pill.width > 0, pill.height > 0, point.x >= pill.minX, point.x < pill.maxX,
              point.y >= pill.minY, point.y < pill.maxY else { return false }
        let r = max(0, min(cornerRadius, pill.width / 2, pill.height / 2))
        let cx = min(max(point.x, pill.minX + r), pill.maxX - r)
        let cy = min(max(point.y, pill.minY + r), pill.maxY - r)
        let dx = point.x - cx, dy = point.y - cy
        return dx * dx + dy * dy <= r * r
    }
}

extension SidebarRowKey {
    /// Rows that show hover controls, so they take the hover only inside their hover pill.
    var hasHoverPill: Bool {
        switch self {
        case .workspace: true
        default: false
        }
    }
}

nonisolated extension SidebarLayout {
    /// Row whose hit area contains `y`, or nil in padding, a section or
    /// group gap, or the drop gap. A row's hit area is its frame plus half
    /// the `rowSpacing` to a neighbor on each side, so consecutive rows'
    /// hit areas meet; the pill stays inset in the frame.
    public func row(at y: CGFloat) -> SidebarRow? {
        guard let i = lastIndex(startingAtOrBefore: y) else { return nil }
        if y < rows[i].maxY { return rows[i] }
        guard i + 1 < rows.count else { return nil }
        let gap = rows[i + 1].y - rows[i].maxY
        guard gap > 0, gap <= rowSpacing else { return nil }
        return y < rows[i].maxY + gap / 2 ? rows[i] : rows[i + 1]
    }

    /// Index of the last row whose top is at or above `y` (rows are sorted
    /// by y). Binary search keeps hit testing O(log n).
    func lastIndex(startingAtOrBefore y: CGFloat) -> Int? {
        var low = 0
        var high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if rows[mid].y <= y { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }
}
