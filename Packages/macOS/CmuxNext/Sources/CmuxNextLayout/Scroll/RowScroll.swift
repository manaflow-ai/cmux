public import CoreGraphics

/// The vertical scroll of one column's rows (plans/cmux-next/rows.md V1, V2):
/// the column scroll reducer behind a small adapter. The reducer speaks
/// column ids, so each live row gets an opaque strip slot id (never derived
/// from the row id) that stays stable while the row lives, which keeps the
/// reducer's camera anchor and remembered focus per row.
public nonisolated struct RowScroll {
    public let state = ColumnScrollState()
    private var slots: [RowID: ColumnID] = [:]
    /// The panes of each row at the last strip: a row that comes under a new id with the panes of a row that left (the
    /// daemon's echo of a key's New Row renames its stand-in rows) keeps that row's slot, so the camera keeps its anchor.
    private var slotPanes: [RowID: Set<PaneID>] = [:]
    private var nextSlot = 0

    public init() {}

    /// The row a strip slot stands for.
    public func row(forSlot slot: ColumnID) -> RowID? {
        slots.first { $0.value == slot }?.key
    }

    /// The panes of the column at the last strip.
    var panes: Set<PaneID> { slotPanes.values.reduce(into: []) { $0.formUnion($1) } }

    /// The rows of `column` as a strip on the vertical axis: x and y
    /// swapped and measured from the column's top. Assigns slots to new rows
    /// and drops those of rows that left, but for a renamed row (``slotPanes``).
    public mutating func strip(rows stack: RowStackGeometry, column: LayoutColumn, panes: [PaneID: CGRect]) -> ColumnStrip {
        let live = Set(column.rows.map(\.id))
        var left = slots.filter { !live.contains($0.key) }
        slots = slots.filter { live.contains($0.key) }
        for row in column.rows where slots[row.id] == nil {
            guard let old = left.keys.first(where: { slotPanes[$0] == Set(row.root.panes) }) else { continue }
            slots[row.id] = left.removeValue(forKey: old)
        }
        slotPanes = Dictionary(column.rows.map { ($0.id, Set($0.root.panes)) }, uniquingKeysWith: { first, _ in first })
        let top = stack.frame.minY
        func transposed(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minY - top, y: rect.minX, width: rect.height, height: rect.width)
        }
        var columns: [ColumnStrip.Column] = []
        for (row, placed) in zip(column.rows, stack.rows) {
            let rowPanes = row.root.panes
            var frames: [PaneID: CGRect] = [:]
            for pane in rowPanes { frames[pane] = panes[pane].map(transposed) }
            columns.append(ColumnStrip.Column(id: slot(for: row.id), frame: transposed(placed.frame), panes: rowPanes, paneFrames: frames))
        }
        return ColumnStrip(columns: columns, viewportWidth: stack.frame.height, contentWidth: stack.contentHeight, gap: stack.gap)
    }

    private mutating func slot(for row: RowID) -> ColumnID {
        if let slot = slots[row] { return slot }
        nextSlot += 1
        let slot = ColumnID("row-slot:\(nextSlot)")
        slots[row] = slot
        return slot
    }
}
