import AppKit
import CmuxMetalListCore
import CmuxNextDesign

/// What the Metal list's last snapshot was made from: the layout, what its rows' frames and group lines read besides
/// the layout (`lineInputs`), and the held rows it gave the engine.
struct SidebarMetalApplied {
    var layout: SidebarLayout
    var shape: Int
    var rows: [ListRow]
}

// A streamed status or title gives the list a new layout whose rows stand where they stood: only what some rows show
// changed. A new snapshot for it read every row's geometry and every held group's lines again and diffed the held rows
// (n5000 stream: `SidebarMetalSnapshot.make` was 303 of the flush's 657 main thread samples on cmux19, CPU p95 old
// 4.0 ms, Metal 8.0). The rows that changed go to the engine in place (`ListLayoutEngine.update(rows:animated:)`).
extension SidebarMetalList {
    /// Hands the engine the held rows of the list's new layout that changed only what they show, with no new snapshot.
    /// False, with nothing changed, when anything else changed (a row's place, height, group or line, the width, a
    /// drag): a snapshot then.
    func updateInPlace(_ list: SidebarListView, animated: Bool) -> Bool {
        // A scroll that brings the visible rows near an edge of the held ones moves them (`clipMoved`): a snapshot.
        guard var last = applied, list.shownDrag == nil, list.external == nil, last.rows.count == held.rows.count,
              let clip = list.enclosingScrollView?.contentView, held.covers(clip.bounds, count: list.displayed.rows.count),
              let changed = Self.contentOnlyChanges(from: last.layout, to: list.displayed),
              shape(of: list) == last.shape else { return false }
        let layout = list.displayed
        var rows: [ListRow] = []
        for index in changed where held.rows.contains(index) {
            let at = index - held.rows.lowerBound
            guard var metal = last.rows[at].content as? SidebarMetalRow, metal.key == layout.rows[index].key else { return false }
            metal.row.content = layout.rows[index].content
            let row = ListRow(id: last.rows[at].id, kind: last.rows[at].kind, content: metal, isDraggable: false)
            last.rows[at] = row
            rows.append(row)
        }
        guard rows.isEmpty || view.engine.update(rows: rows, animated: animated) else { return false }
        last.layout = layout
        applied = last
        counters.updatesInPlace += 1
        return true
    }

    /// The indices of `new`'s rows that differ from `old`'s only in what they show (`SidebarRow.content`); nil when
    /// anything else differs.
    nonisolated static func contentOnlyChanges(from old: SidebarLayout, to new: SidebarLayout) -> [Int]? {
        guard old.rows.count == new.rows.count, old.totalHeight == new.totalHeight, old.gapY == new.gapY,
              old.gapHeight == new.gapHeight, old.gapShift == new.gapShift, old.rowSpacing == new.rowSpacing,
              old.pinnedChatsY == new.pinnedChatsY, old.earlierChatsY == new.earlierChatsY else { return nil }
        var changed: [Int] = []
        for index in new.rows.indices where old.rows[index] != new.rows[index] {
            var shape = new.rows[index]
            shape.content = old.rows[index].content
            guard shape == old.rows[index] else { return nil }
            changed.append(index)
        }
        return changed
    }

    /// What the held rows' frames and group lines read besides the layout: the row geometry (width, inset, indent),
    /// each group's parent and color, and the lines' settings.
    func shape(of list: SidebarListView) -> Int {
        var groups = 0
        for (id, group) in list.groups {
            var hasher = Hasher()
            hasher.combine(id)
            hasher.combine(group.parent)
            hasher.combine(group.tint)
            groups &+= hasher.finalize()
        }
        var tints = 0
        for (id, tint) in list.drawnTints {
            var hasher = Hasher()
            hasher.combine(id)
            hasher.combine(tint)
            tints &+= hasher.finalize()
        }
        var hasher = Hasher()
        hasher.combine(groups)
        hasher.combine(tints)
        for level in 0..<4 {
            let frame = list.pillFrame(level: level, header: level == 0, y: 0, height: 1)
            hasher.combine(frame.minX)
            hasher.combine(frame.width)
        }
        hasher.combine(list.bounds.width)
        hasher.combine(list.model.showsColors)
        hasher.combine(list.model.groupHeaderDetails)
        hasher.combine(list.legacyNestedRails)
        hasher.combine(list.suppressed)
        return hasher.finalize()
    }
}
