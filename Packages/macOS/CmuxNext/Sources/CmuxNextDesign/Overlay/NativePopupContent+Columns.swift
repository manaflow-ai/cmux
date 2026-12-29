import AppKit

/// The columns layout (`NativePopupModel.columns`), as the web model picker's columns draw it
/// (quickModelColumns.css): the search row with its accessory (the account avatar) at the leading
/// edge, the rows that span the popup (a readiness note), then the columns side by side, each in
/// its own scroll view, then the footer. The page decides every column, row and check; this only
/// lays them out and moves the keyboard's highlight among them.
extension NativePopupContent {
    /// The search row's height: a 28 pt field with a 4 pt band above and below.
    static let columnsSearchRow: CGFloat = 36
    /// The band's cap when the page names none, as the web frame's (259 px less its search row).
    static let columnsDefaultHeight: CGFloat = 220

    func addColumns(_ model: NativePopupModel) {
        var views: [(NativePopupRow, NSView)] = []
        if let accessory = model.searchAccessory {
            let tab = NativePopupRailTab(row: accessory, placement: .symbols)
            tab.showsAccentBar = false
            tab.onActivate = { [weak self, weak tab] in
                guard let self, let tab else { return }
                activate(accessory, view: tab)
            }
            searchAccessoryTab = tab
            addSubview(tab)
            views.append((accessory, tab))
        }
        for row in model.rows {
            let view = makeRow(row, hasIconColumn: model.rows.contains { $0.icon != nil })
            addSubview(view)
            views.append((row, view))
        }
        for column in model.columns ?? [] {
            let view = NativePopupColumnView(column: column)
            let hasIcons = column.rows.contains { $0.icon != nil }
            for row in column.rows {
                let cell: NSView
                if column.rail == true {
                    let tab = NativePopupRailTab(row: row, placement: .symbols)
                    tab.showsAccentBar = false
                    tab.onActivate = { [weak self, weak tab] in
                        guard let self, let tab else { return }
                        activate(row, view: tab)
                    }
                    cell = tab
                } else {
                    cell = makeRow(row, hasIconColumn: hasIcons)
                }
                view.document.addSubview(cell)
                views.append((row, cell))
            }
            columnViews.append(view)
            addSubview(view)
        }
        for row in model.footer ?? [] {
            let view = makeRow(row, hasIconColumn: false)
            addSubview(view)
            views.append((row, view))
        }
        rowViews = views
    }

    func placePopupView(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    /// Lays the columns layout out; returns the content height.
    func layoutColumns(title: NSView?, search: NSView?) -> CGFloat {
        guard let model else { return 0 }
        let width = bounds.width, inset = PopupStyle.standard.padding, hairline = Metrics.lineWidth(0.5)
        let columns = model.columns ?? []
        let byID = Dictionary(rowViews.map { ($0.0.id, $0.1) }, uniquingKeysWith: { first, _ in first })
        var lines: [NSRect] = []
        var y: CGFloat = 0
        if let title {
            placePopupView(title, NSRect(x: inset + 7, y: inset, width: max(0, width - inset * 2 - 14), height: 24))
            y = inset + 24
        }
        // The search row: the accessory over the first column, its divider running up through it.
        let row = Self.columnsSearchRow
        let lead = model.searchAccessory == nil ? inset : CGFloat(columns.first?.width ?? 48)
        if let tab = searchAccessoryTab {
            let side = PopupStyle.standard.rowHeight
            placePopupView(tab, NSRect(x: (lead - side) / 2, y: y + (row - side) / 2, width: side, height: side))
            lines.append(NSRect(x: lead - hairline, y: y, width: hairline, height: row))
        }
        if let search { placePopupView(search, NSRect(x: lead + 4, y: y + (row - 28) / 2, width: max(0, width - lead - inset - 8), height: 28)) }
        y += row
        lines.append(NSRect(x: 0, y: y, width: width, height: hairline))
        y += hairline
        // The rows that span the popup (the chat's readiness), then a hairline.
        if !model.rows.isEmpty {
            for spanning in model.rows {
                guard let view = byID[spanning.id] else { continue }
                let height = Self.height(of: spanning, view: view)
                placePopupView(view, NSRect(x: inset, y: y, width: max(0, width - inset * 2), height: height))
                y += height
            }
            lines.append(NSRect(x: 0, y: y, width: width, height: hairline))
            y += hairline
        }
        // The columns: as tall as the tallest, up to the cap, and never shorter than they have been.
        var fixed: Double = 0, flexible = 0
        for column in columns {
            if let w = column.width { fixed += w } else { flexible += 1 }
        }
        let rest = flexible > 0 ? max(0, (width - CGFloat(fixed)) / CGFloat(flexible)) : 0
        var heights: [CGFloat] = []
        heights.reserveCapacity(columns.count)
        for column in columns {
            var cursor = inset
            let columnWidth = column.width.map { CGFloat($0) } ?? rest
            for item in column.rows {
                guard let cell = byID[item.id] else { continue }
                if let tab = cell as? NativePopupRailTab {
                    let side = PopupStyle.standard.rowHeight
                    placePopupView(tab, NSRect(x: (columnWidth - side) / 2, y: cursor, width: side, height: side))
                    cursor += side + Metrics.space1
                } else {
                    let height = Self.height(of: item, view: cell)
                    placePopupView(cell, NSRect(x: inset, y: cursor, width: max(0, columnWidth - inset * 2), height: height))
                    cursor += height
                }
            }
            heights.append(cursor + inset)
        }
        let cap = CGFloat(model.columnsHeight ?? Double(Self.columnsDefaultHeight))
        let band = min(cap, max(columnsBandFloor, heights.max() ?? 0))
        columnsBandFloor = band
        var x: CGFloat = 0
        for (index, (column, view)) in zip(columns, columnViews).enumerated() {
            let columnWidth = column.width.map { CGFloat($0) } ?? rest
            placePopupView(view, NSRect(x: x, y: y, width: columnWidth, height: band))
            placePopupView(view.document, NSRect(x: 0, y: 0, width: columnWidth, height: max(band, heights[index])))
            x += columnWidth
            if index < columns.count - 1 { lines.append(NSRect(x: x - hairline, y: y, width: hairline, height: band)) }
        }
        y += band
        // The footer under a hairline.
        if let footer = model.footer, !footer.isEmpty {
            lines.append(NSRect(x: 0, y: y, width: width, height: hairline))
            y += hairline
            for item in footer {
                guard let view = byID[item.id] else { continue }
                let height = Self.height(of: item, view: view)
                placePopupView(view, NSRect(x: inset, y: y, width: max(0, width - inset * 2), height: height))
                y += height
            }
            y += inset
        }
        placeLines(lines)
        return y
    }

    /// One hairline view per rect, reused across layouts.
    private func placeLines(_ rects: [NSRect]) {
        while columnsLines.count < rects.count {
            let line = NSBox.separator()
            addSubview(line)
            columnsLines.append(line)
        }
        for (line, rect) in zip(columnsLines, rects) {
            placePopupView(line, rect)
            if line.isHidden { line.isHidden = false }
        }
        for line in columnsLines.dropFirst(rects.count) where !line.isHidden { line.isHidden = true }
    }

    /// A row's height in the columns layout and the rail: a slider's own height, else
    /// cmux-design-core's `overlay.rowHeight` for its kind, read once per kind.
    static func height(of row: NativePopupRow, view: NSView) -> CGFloat {
        if let slider = view as? NativePopupSliderView { return slider.preferredHeight }
        return rowHeights[RowHeightKey(kind: row.kind, hasCaption: row.caption != nil)] ?? PopupStyle.standard.rowHeight
    }

    private struct RowHeightKey: Hashable {
        let kind: NativePopupRowKind
        let hasCaption: Bool
    }

    /// Every kind's height with and without a caption, resolved once (the inputs are a closed set).
    private static let rowHeights: [RowHeightKey: CGFloat] = {
        let kinds: [NativePopupRowKind] = [.action, .toggle, .choice, .section, .separator, .text, .slider, .submenu, .textField]
        var table: [RowHeightKey: CGFloat] = [:]
        for kind in kinds {
            for hasCaption in [false, true] {
                let request = RowHeightRequest(kind: kind.rawValue, hasCaption: hasCaption,
                                               standardRowHeight: PopupStyle.standard.rowHeight)
                table[RowHeightKey(kind: kind, hasCaption: hasCaption)] =
                    DesignCore.value("overlay.rowHeight", request, as: Double.self, else: request.standardRowHeight)
            }
        }
        return table
    }()

    // MARK: Keys

    var firstListColumnRowID: String? {
        guard let columns = keyColumns else { return nil }
        return DesignCore.value("overlay.firstListColumnRow", ColumnKeyRequest(columns: columns, key: 0),
                                as: String?.self, else: nil)
    }

    /// Up and Down stay in the highlighted row's column and stop at its ends; Left and Right move
    /// to the next column's checked row (else its first). Other keys fall through (nil). The rule
    /// is cmux-design-core's `overlay.columnKey`, over the rows the keys can reach.
    func handleColumnKey(_ key: UInt16) -> Bool? {
        guard let columns = keyColumns else { return nil }
        let reply = DesignCore.value("overlay.columnKey",
                                     ColumnKeyRequest(columns: columns, selected: selected, key: key),
                                     as: ColumnKeyReply.self, else: ColumnKeyReply(outcome: .unhandled, id: nil))
        switch reply.outcome {
        case .unhandled: return nil
        case .stays: return true
        case .moves:
            guard let next = reply.id, next != selected else { return true }
            selected = next
            selectionReason = "keyboard"
            paintSelection()
            emit(.highlight, next, nil)
            return true
        }
    }

    /// The model's columns as the key ops read them: first each column's rows the keys can reach
    /// (``listRows``, in their drawn order), then its other rows as disabled, so a highlight
    /// on one still names its column.
    private var keyColumns: [KeyColumn]? {
        guard let columns = model?.columns else { return nil }
        let enabled = listRows
        return columns.map { column in
            let ids = Set(column.rows.map(\.id))
            let reachable = enabled.filter { ids.contains($0.id) }.map { row in
                KeyRow(id: row.id, kind: "action", disabled: false, checked: row.checked == true)
            }
            let reached = Set(reachable.map(\.id))
            let others = column.rows.filter { !reached.contains($0.id) }.map {
                KeyRow(id: $0.id, kind: "action", disabled: true, checked: false)
            }
            return KeyColumn(rail: column.rail == true, rows: reachable + others)
        }
    }
}

private nonisolated struct RowHeightRequest: Encodable {
    /// The `NativePopupRowKind` raw value.
    let kind: String
    let hasCaption: Bool
    let standardRowHeight: Double
}

private nonisolated struct KeyRow: Encodable {
    let id: String
    let kind: String
    let disabled: Bool
    let checked: Bool
}

private nonisolated struct KeyColumn: Encodable {
    let rail: Bool
    let rows: [KeyRow]
}

private nonisolated struct ColumnKeyRequest: Encodable {
    let columns: [KeyColumn]
    var selected: String?
    let key: UInt16
}

private nonisolated struct ColumnKeyReply: Decodable {
    nonisolated enum Outcome: String, Decodable { case unhandled, stays, moves }
    let outcome: Outcome
    let id: String?
}

/// One column: a vertical scroll view with a flipped document that holds its rows.
@MainActor
final class NativePopupColumnView: OverlayScrollView {
    let column: NativePopupColumn
    let document = NativePopupRailStripDocument()

    init(column: NativePopupColumn) {
        self.column = column
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = column.rail != true
        autohidesScrollers = true
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .none
        documentView = document
        setAccessibilityLabel(column.label)
        setAccessibilityIdentifier(column.id)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
