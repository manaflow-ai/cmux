import AppKit
import CmuxMetalListCore

/// The Metal list's rows for the list's layout now: one Metal row per held layout row (`SidebarMetalWindow`), as tall
/// as from its top to the next row's (the last to the layout's end), so every row stands at the y the layout gives it;
/// with the slices of the group lines that cross each row's slot.
enum SidebarMetalSnapshot {
    @MainActor static func make(_ list: SidebarListView, window: SidebarMetalWindow) -> ListSnapshot {
        // One read of the row geometry for every row's frame: read per row, it was 70 % of the main thread while
        // 5,000 rows streamed or a row was carried (the list bench's n5000 profile on cmux21).
        list.withRowGeometry { make(list, layout: list.displayed, window: window) }
    }

    @MainActor private static func make(_ list: SidebarListView, layout: SidebarLayout, window: SidebarMetalWindow) -> ListSnapshot {
        let rows = layout.rows
        let held = window.rows
        var slices = [[SidebarMetalLineSlice]](repeating: [], count: held.count)
        let lineReach = Self.lineReach
        // The lines of the groups the held rows sit in: not every group's of the list.
        let reach = NSRect(x: 0, y: window.top, width: list.bounds.width, height: max(0, window.bottom - window.top))
        for line in list.groupLines(layout, around: reach) {
            add(line, isBlockRail: false, rows: rows, layout: layout, held: held, lineReach: lineReach, into: &slices)
            if let rail = line.blockRailLine {
                add(rail, isBlockRail: true, rows: rows, layout: layout, held: held, lineReach: lineReach, into: &slices)
            }
        }
        var items: [ListRow] = []
        items.reserveCapacity(held.count)
        for index in held {
            let row = rows[index]
            let next = index + 1 < rows.count ? rows[index + 1].y : max(layout.totalHeight, row.y + row.height)
            var metal = SidebarMetalRow(layoutRow: row, frame: list.frame(for: row), slot: max(0, next - row.y))
            metal.lines = slices[index - held.lowerBound]
            var item = ListRow(id: SidebarMetalRow.id(row.key), kind: SidebarMetalRow.kind(row.key), content: metal,
                               isDraggable: false)
            // A row opens and closes as its view did: its own frame's height, short of the spacing below it.
            item.motionHeight = metal.frame.maxY
            items.append(item)
        }
        return ListSnapshot(sections: [ListSection(id: "sidebar", rows: items)])
    }

    /// How far past a row's slot a line's end still shows in it: a block's light fades over its first two rows and its
    /// rim over one (`GroupLineView.updateShape`); caps, cuts and corners are shorter.
    @MainActor static var lineReach: CGFloat { 3 * SidebarDensityTokens.rowHeight }

    /// `line` on every held row whose slot it crosses.
    private static func add(_ line: SidebarGroupLine, isBlockRail: Bool, rows: [SidebarRow], layout: SidebarLayout,
                            held: Range<Int>, lineReach: CGFloat, into slices: inout [[SidebarMetalLineSlice]]) {
        guard line.frame.height > 0, line.frame.width > 0 else { return }
        let crossed = layout.rowIndices(from: line.frame.minY, to: line.frame.maxY).clamped(to: held)
        for index in crossed {
            let top = rows[index].y
            let bottom = index + 1 < rows.count ? rows[index + 1].y : max(layout.totalHeight, top + rows[index].height)
            guard bottom > line.frame.minY, top < line.frame.maxY else { continue }
            slices[index - held.lowerBound].append(SidebarMetalLineSlice(line, rowY: top, slot: bottom - top, reach: lineReach,
                                                                         isBlockRail: isBlockRail))
        }
    }
}
