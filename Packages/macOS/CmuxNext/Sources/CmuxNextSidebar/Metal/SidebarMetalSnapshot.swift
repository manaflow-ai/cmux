import AppKit
import CmuxMetalListCore

/// The Metal list's rows for the list's layout now: one Metal row per layout row, as tall as from its top to the next
/// row's (the last to the layout's end), so every row stands at the y the layout gives it; with the slices of the
/// group lines that cross each row's slot.
enum SidebarMetalSnapshot {
    @MainActor static func make(_ list: SidebarListView) -> ListSnapshot {
        // One read of the row geometry for every row's frame: read per row, it was 70 % of the main thread while
        // 5,000 rows streamed or a row was carried (the list bench's n5000 profile on cmux21).
        list.withRowGeometry { make(list, layout: list.displayed) }
    }

    @MainActor private static func make(_ list: SidebarListView, layout: SidebarLayout) -> ListSnapshot {
        let rows = layout.rows
        var slices = [[SidebarMetalLineSlice]](repeating: [], count: rows.count)
        for line in list.groupLines(layout) {
            add(line, isBlockRail: false, rows: rows, layout: layout, into: &slices)
            if let rail = line.blockRailLine { add(rail, isBlockRail: true, rows: rows, layout: layout, into: &slices) }
        }
        var items: [ListRow] = []
        items.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            let next = index + 1 < rows.count ? rows[index + 1].y : max(layout.totalHeight, row.y + row.height)
            var metal = SidebarMetalRow(layoutRow: row, frame: list.frame(for: row), slot: max(0, next - row.y))
            metal.lines = slices[index]
            items.append(ListRow(id: SidebarMetalRow.id(row.key), kind: SidebarMetalRow.kind(row.key), content: metal,
                                 isDraggable: false))
        }
        return ListSnapshot(sections: [ListSection(id: "sidebar", rows: items)])
    }

    /// `line` on every row whose slot it crosses.
    private static func add(_ line: SidebarGroupLine, isBlockRail: Bool, rows: [SidebarRow], layout: SidebarLayout,
                            into slices: inout [[SidebarMetalLineSlice]]) {
        guard line.frame.height > 0, line.frame.width > 0 else { return }
        for index in layout.rowIndices(from: line.frame.minY, to: line.frame.maxY) {
            let top = rows[index].y
            let bottom = index + 1 < rows.count ? rows[index + 1].y : max(layout.totalHeight, top + rows[index].height)
            guard bottom > line.frame.minY, top < line.frame.maxY else { continue }
            slices[index].append(SidebarMetalLineSlice(line, rowY: top, isBlockRail: isBlockRail))
        }
    }
}
