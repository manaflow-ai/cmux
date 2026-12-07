public import CoreGraphics

/// The vertical scroll of one column's rows (plans/cmux-next/rows.md V1, V2):
/// the column scroll reducer behind a small adapter. The reducer speaks
/// column ids, so each live row gets an opaque strip slot id (never derived
/// from the row id) that stays stable while the row lives, which keeps the
/// reducer's camera anchor and remembered focus per row.
public nonisolated struct RowScroll {
    private static let implicitRowID = RowID("implicit:row")

    public let state = ColumnScrollState()
    /// Exact pane set last synced into this row scroll (used to migrate state across provisional `ColumnID` handoffs).
    public var panes: Set<PaneID> = []
    private var slots: [RowID: ColumnID] = [:]
    private var slotPanes: [RowID: Set<PaneID>] = [:]
    private var nextSlot = 0

    public init() {}

    /// The row a strip slot stands for.
    public func row(forSlot slot: ColumnID) -> RowID? {
        slots.first { $0.value == slot }?.key
    }

    /// The rows of `column` as a strip on the vertical axis: x and y
    /// swapped and measured from the column's top. Migrates opaque slot ids across provisional `RowID` handoffs
    /// when a departed row and an appearing row share the exact same pane set, keeping camera anchors stable.
    public mutating func strip(rows stack: RowStackGeometry, column: LayoutColumn, panes: [PaneID: CGRect]) -> ColumnStrip {
        let live = Set(column.rows.map(\.id))
        var departed = slots.filter { !live.contains($0.key) }
        slots = slots.filter { live.contains($0.key) }
        for row in column.rows where slots[row.id] == nil {
            let rowPaneSet = Set(row.root.panes)
            guard !rowPaneSet.isEmpty,
                  let oldID = departed.keys.first(where: { slotPanes[$0] == rowPaneSet }),
                  let carried = departed.removeValue(forKey: oldID) else { continue }
            slots[row.id] = carried
        }
        let top = stack.frame.minY
        func transposed(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minY - top, y: rect.minX, width: rect.height, height: rect.width)
        }
        var columns: [ColumnStrip.Column] = []
        var nextSlotPanes: [RowID: Set<PaneID>] = [:]
        for (row, placed) in zip(column.rows, stack.rows) {
            let rowPanes = row.root.panes
            nextSlotPanes[row.id] = Set(rowPanes)
            var frames: [PaneID: CGRect] = [:]
            for pane in rowPanes { frames[pane] = panes[pane].map(transposed) }
            columns.append(ColumnStrip.Column(id: slot(for: row.id), frame: transposed(placed.frame), panes: rowPanes, paneFrames: frames))
        }
        slotPanes = nextSlotPanes
        self.panes = Set(column.root.panes)
        return ColumnStrip(columns: columns, viewportWidth: stack.frame.height, contentWidth: stack.contentHeight, gap: stack.gap)
    }

    /// Single-row vertical strip for a fitting column or `.splits` screen so `state` stays initialized at offset 0
    /// and the first overflowing row animates instead of snapping via `old == None`.
    public mutating func singleRowStrip(frame: CGRect, panes rowPanes: [PaneID], paneFrames: [PaneID: CGRect], gap: CGFloat) -> ColumnStrip {
        let top = frame.minY
        func transposed(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minY - top, y: rect.minX, width: rect.height, height: rect.width)
        }
        let rowID = slots.count == 1 ? (slots.keys.first ?? Self.implicitRowID) : Self.implicitRowID
        let id = slot(for: rowID)
        slots = [rowID: id]
        let paneSet = Set(rowPanes)
        slotPanes = [rowID: paneSet]
        panes = paneSet
        var frames: [PaneID: CGRect] = [:]
        for pane in rowPanes { frames[pane] = paneFrames[pane].map(transposed) }
        return ColumnStrip(
            columns: [ColumnStrip.Column(id: id, frame: transposed(frame), panes: rowPanes, paneFrames: frames)],
            viewportWidth: frame.height, contentWidth: frame.height, gap: gap
        )
    }

    private mutating func slot(for row: RowID) -> ColumnID {
        if let slot = slots[row] { return slot }
        nextSlot += 1
        let slot = ColumnID("row-slot:\(nextSlot)")
        slots[row] = slot
        return slot
    }
}
