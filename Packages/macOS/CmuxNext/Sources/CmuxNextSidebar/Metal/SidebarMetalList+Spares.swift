import AppKit

// Spare row views, made while the list idles, for the rows a scroll brings in next (`SidebarMetalTemplates.stock`).
// A row a scroll brings in takes the view of a row that left the reach; the first frames of a fling from the top bring
// rows in before any row leaves, and each made a view and laid it out from nothing in the frame: n50 over-list fling on
// cmux19, 7 views made, CPU p95 old 14.0 ms, Metal 22.9 (the same fling with the views made, 15.4).
extension SidebarMetalList {
    /// How far past the reach (the rows the list would realize) a spare stands ready: two bands of `overscan`, the rows
    /// a fling's first frames bring in before a row leaves.
    static var spareBand: CGFloat { SidebarStyle.overscan * 2 }

    /// Stocks spares on a turn with nothing to draw (no change, no scroll, no motion; a spinner turning is not a change),
    /// once the clip, the layout's rows or the views made and taken differ from what the stock was last found full for.
    /// A streamed status changes none of them, so its turns look at nothing.
    func stockSparesWhenIdle() {
        guard !view.engine.needsDisplay, !view.engine.hasMotion, !view.surface.inMotion, let list,
              let clip = list.enclosingScrollView?.contentView.bounds else { return }
        let state = [Double(clip.minY), Double(clip.width), Double(clip.height),
                     Double(list.displayed.rows.count), Double(list.displayed.totalHeight),
                     Double(templates.made + templates.retaken + templates.sparesTaken)]
        guard templates.stockedFor != state else { return }
        if stockSpare() {
            // One view a turn, each after the run loop has taken what came in meanwhile.
            RunLoop.main.perform {}
            CFRunLoopWakeUp(CFRunLoopGetMain())
        } else {
            templates.stockedFor = state
            prewarmLooks()
        }
    }

    /// Makes one spare for the nearest row within `spareBand` past the reach whose class has fewer views free (and
    /// spares) than such rows; true when it made one. Laid out once with that row, so its layers exist when a row
    /// takes it.
    @discardableResult
    func stockSpare() -> Bool {
        guard let list, templates.spareCount < SidebarMetalTemplates.spareLimit,
              let clip = list.enclosingScrollView?.contentView.bounds, clip.height > 0 else { return false }
        let reach = clip.insetBy(dx: 0, dy: -SidebarStyle.overscan)
        let touched = Set(keptKeys(list))
        let free: (SidebarRowKey) -> Bool = { other in
            if touched.contains(other) { return false }
            guard let row = list.displayed.row(for: other) else { return true }
            return !list.frame(for: row).intersects(reach)
        }
        return list.withRowGeometry {
            let available = templates.availableByClass(free: free)
            var wanted: [ObjectIdentifier: Int] = [:]
            for row in rowsPast(reach, in: list) where templates.existing(row.key) == nil {
                let rowClass = SidebarRowViewPool.rowClass(for: row.key)
                let count = (wanted[ObjectIdentifier(rowClass)] ?? 0) + 1
                wanted[ObjectIdentifier(rowClass)] = count
                guard count > available[ObjectIdentifier(rowClass), default: 0] else { continue }
                let spare = rowClass.init(key: row.key)
                shelf.addSubview(spare)
                list.wire(spare, key: row.key)
                let frame = list.frame(for: row)
                spare.frame = CGRect(origin: .zero, size: frame.size)
                spare.targetSize = frame.size
                list.configure(spare, row: row, animated: false)
                Self.settle(spare)
                templates.stock(spare)
                return true
            }
            return false
        }
    }

    /// The rows within `spareBand` below `reach` and above it, nearest first.
    private func rowsPast(_ reach: CGRect, in list: SidebarListView) -> [SidebarRow] {
        let rows = list.displayed.rows
        guard !rows.isEmpty else { return [] }
        var below: [SidebarRow] = [], above: [SidebarRow] = []
        var index = list.displayed.lastIndex(startingAtOrBefore: reach.maxY) ?? 0
        while index < rows.count, rows[index].y < reach.maxY + Self.spareBand {
            if rows[index].y >= reach.maxY { below.append(rows[index]) }
            index += 1
        }
        index = (list.displayed.lastIndex(startingAtOrBefore: reach.minY) ?? -1)
        while index >= 0, rows[index].maxY > reach.minY - Self.spareBand {
            if rows[index].maxY <= reach.minY { above.append(rows[index]) }
            index -= 1
        }
        return below + above
    }
}
