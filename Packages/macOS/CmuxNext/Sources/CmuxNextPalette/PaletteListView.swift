import AppKit
import CmuxNextDesign
import CmuxNextCompat

/// The result list: an `NSTableView` with reused row views. Only visible
/// rows exist. New results update the rows on screen in place without
/// animation (no flicker, ``setSections(_:)``); selection and hover update
/// just the affected row views.
final class PaletteListView: OverlayScrollView, NSTableViewDataSource, NSTableViewDelegate {
    enum DisplayRow {
        /// A section header; `isFirst` when it is the list's first row (4 pt above its text, not 12).
        case header(String, isFirst: Bool)
        case item(PaletteRow)

        var isHeader: Bool {
            if case .header = self { return true }
            return false
        }

        /// The row's height kind: a row kept in place keeps its height, so an update in place needs the same kinds.
        var heightKind: Int {
            switch self {
            case .header(_, let isFirst): isFirst ? 1 : 2
            case .item: 0
            }
        }

        /// What the row shows: its result's id, or its header's title.
        var key: String {
            switch self {
            case .header(let title, _): "header:" + title
            case .item(let row): row.id
            }
        }
    }

    /// Cells the table asked the data source for (`tableView(_:viewFor:row:)`): a row it made or took again.
    /// An update in place asks for none for the rows it keeps.
    private(set) var cellsAsked = 0

    var onHover: ((String?) -> Void)?
    /// Whether a panel over the list (the Cmd-K Actions panel, the shortcut recorder) covers this point, in window
    /// coordinates: a row under it is not hovered (Lucas 2026-12-07: the pointer must not reach behind the panel).
    var isCovered: ((NSPoint) -> Bool)?
    /// The pointer moved over the list (hover after a real mouse move, not a scroll).
    var onPointerMove: ((String?) -> Void)?
    var onActivate: ((String) -> Void)?
    /// A middle-click on a row: close it, as Cmd-W does (Tab Search: the row's tab).
    var onMiddleClick: ((String) -> Void)?

    private let table = PaletteTableView()
    #if DEBUG
    var captureDebugDescription: String {
        let available = table.visibleRect
        var cells: [String] = []
        table.enumerateAvailableRowViews { _, row in
            guard cells.count < 3 else { return }
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false)
            cells.append("r\(row):\(cell.map { String(describing: type(of: $0)) } ?? "nil")/\(cell?.frame ?? .zero)")
        }
        return "list=\(frame) hidden=\(isHidden) ancestorHidden=\(isHiddenOrHasHiddenAncestor) table=\(table.frame) rows=\(rows.count) tableRows=\(table.numberOfRows) visible=\(available) cells=\(cellsAsked) available=\(cells.joined(separator: ","))"
    }
    #endif
    /// The row a middle press went down on (`onMiddleClick`).
    private var middlePressID: String?
    private var rows: [DisplayRow] = []
    private var rowIndexByID: [String: Int] = [:]
    /// The header and result row heights the table holds (``rowHeights``): rows kept in place keep theirs, so
    /// results set under other heights (a settings change no text size or window size follows) reload.
    private var heldHeights: [CGFloat] = []
    private var selectedID: String?
    private var hoveredID: String?
    /// No rubber band while every result fits.
    private var scrollFit: ScrollFitElasticity?
    /// Raycast's knob (Lucas 2026-12-08, measured on a 2x capture): 6 pt wide, 2 pt from the card's edge, the
    /// ink at about 40 % on the dark card; twice the shared thin knob, so it reads as a handle on the big card.
    static let knobLook = ThinScroller.KnobLook(thickness: 6, expandedThickness: 8, alpha: 0.4, expandedAlpha: 0.5)

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = true
        // The sidebar's thin knob on no track: the stock scroller drew a gray track on a Mac set to
        // show legacy scroll bars and took its width from every row (Lawrence 2026-11-15).
        SystemScrollers.followThin(self)
        (verticalScroller as? ThinScroller)?.knobLook = Self.knobLook
        automaticallyAdjustsContentInsets = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("palette.column"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.gridStyleMask = []
        table.focusRingType = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.onMouseMoved = { [weak self] point in self?.updateHover(at: point, pointerMoved: true) }
        table.onMouseExited = { [weak self] in self?.onHover?(nil) }
        table.onClick = { [weak self] row in self?.activate(row: row) }
        // The press holds the row's id, not its index: a search that lands before the release may put another
        // row at that index, and the release then closes nothing.
        table.onMiddleDown = { [weak self] row in self?.middlePressID = self?.itemID(at: row) }
        table.onMiddleClick = { [weak self] row in
            guard let self, let id = itemID(at: row), id == middlePressID else { return }
            middlePressID = nil
            onMiddleClick?(id)
        }
        documentView = table
        contentView.postsBoundsChangedNotifications = true
        // queue: .main runs inline for the clip view's post on main (scroll order kept).
        boundsObserver = MainActorObservation(NSView.boundsDidChangeNotification, object: contentView) { [weak self] in
            self?.boundsChanged()
        }
        scrollFit = ScrollFitElasticity(scrollView: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var boundsObserver: MainActorObservation?

    // MARK: Updates from the model

    func setSections(_ sections: [PaletteResultSection]) {
        var rows: [DisplayRow] = []
        var index: [String: Int] = [:]
        for section in sections {
            if !section.title.isEmpty { rows.append(.header(section.title, isFirst: rows.isEmpty)) }
            for row in section.rows {
                index[row.id] = rows.count
                rows.append(.item(row))
            }
        }
        let shown = self.rows, heights = rowHeights
        self.rows = rows
        rowIndexByID = index
        if heights != heldHeights || !updateInPlace(from: shown) { table.reloadData() }
        heldHeights = heights
        syncTableSelection()
        // Size the table now, not at the next display, so the rubber band
        // matches the new results before the next scroll event.
        table.tile()
    }

    /// Shows `rows` in the rows the table has, when they keep the shape of `shown` (a header where a header was, a
    /// result where a result was, so every height stays): each row view and cell the table holds is configured again
    /// with its new row, as a reused one is, and rows past the old end are inserted or removed. False when the shape
    /// changed (the caller reloads). A reload took every row out of the table and made each one again, with its first
    /// layout: every palette open (its first frame, then the full list after it) paid that for rows it already showed.
    private func updateInPlace(from shown: [DisplayRow]) -> Bool {
        let kept = min(shown.count, rows.count)
        guard kept > 0, table.numberOfRows == shown.count,
              (0..<kept).allSatisfy({ shown[$0].heightKind == rows[$0].heightKind }) else { return false }
        if rows.count > shown.count {
            table.insertRows(at: IndexSet(integersIn: shown.count..<rows.count), withAnimation: [])
        } else if rows.count < shown.count {
            table.removeRows(at: IndexSet(integersIn: rows.count..<shown.count), withAnimation: [])
        }
        var stale = IndexSet()
        table.enumerateAvailableRowViews { rowView, row in
            // Rows past the kept ones were just inserted (made for their rows); -1 is a row view leaving.
            guard (0..<kept).contains(row) else { return }
            if let rowView = rowView as? PaletteTableRowView {
                // Another row in this place: a hover fade asked for the old one is dropped, as on reuse.
                if shown[row].key != rows[row].key { rowView.dropPendingFade() }
                style(rowView, row: row)
            }
            if !fill(table.view(atColumn: 0, row: row, makeIfNecessary: false), row: row) { stale.insert(row) }
        }
        // A cell of another kind than its row's (none expected while the shape holds) is asked for again.
        if !stale.isEmpty { table.reloadData(forRowIndexes: stale, columnIndexes: IndexSet(integer: 0)) }
        return true
    }

    /// The row view's state for row `row` (selected, hovered), as the table's delegate gives a new one.
    private func style(_ view: PaletteTableRowView, row: Int) {
        if case .item(let item) = rows[row] {
            view.isPaletteSelected = item.id == selectedID
            view.isHovered = item.id == hoveredID
        } else {
            view.isPaletteSelected = false
            view.isHovered = false
        }
    }

    /// Configures `cell` for row `row`; false when it is not a cell of that row's kind.
    private func fill(_ cell: NSView?, row: Int) -> Bool {
        switch rows[row] {
        case .header(let title, _):
            guard let cell = cell as? PaletteSectionHeaderCell else { return false }
            cell.title = title
        case .item(let item):
            guard let cell = cell as? PaletteRowCell else { return false }
            cell.configure(item, isSelected: item.id == selectedID)
        }
        return true
    }

    func setSelection(_ id: String?) {
        let old = selectedID
        selectedID = id
        refresh(old)
        refresh(id)
        syncTableSelection()
    }

    /// The table's own selection follows the palette's, so VoiceOver reads and announces the
    /// selected row (cx-9ce.44). Nothing draws it (`selectionHighlightStyle` is `.none`), and
    /// clicks never select (`shouldSelectRow`): the search field keeps the keyboard.
    private func syncTableSelection() {
        let rows = selectedID.flatMap { rowIndexByID[$0] }.map { IndexSet(integer: $0) } ?? IndexSet()
        if table.selectedRowIndexes != rows { table.selectRowIndexes(rows, byExtendingSelection: false) }
    }

    func setHover(_ id: String?) {
        let old = hoveredID
        hoveredID = id
        // Moving from one row to the next retargets at once, with no fade gap; only entering the
        // list and leaving it fade.
        let animated = old == nil || id == nil
        refresh(old, hoverAnimated: animated)
        refresh(id, hoverAnimated: animated)
    }

    func scrollToSelection() {
        guard let id = selectedID, let row = rowIndexByID[id] else { return }
        // Keep the section header visible when selecting a section's first row.
        if row > 0, case .header = rows[row - 1] { table.scrollRowToVisible(row - 1) }
        table.scrollRowToVisible(row)
    }

    /// Configures every row again, in the current text size (#26606).
    func reloadRows() {
        table.reloadData()
        heldHeights = rowHeights
        syncTableSelection()
    }

    func relayoutRows() {
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        heldHeights = rowHeights
    }

    #if DEBUG
    /// Reparenting the scroll view for a bitmap shot bypasses the window-backed display pass that normally
    /// paints its clip, table and view-based cells. Ask each visible layer to draw before the parent cache walks it.
    func prepareForOffscreenCapture() {
        tile()
        layoutSubtreeIfNeeded()
        contentView?.layoutSubtreeIfNeeded()
        documentView?.layoutSubtreeIfNeeded()

        let views: [NSView] = [self, contentView, documentView].compactMap { $0 }
        for view in views {
            view.needsDisplay = true
            view.displayIfNeeded()
        }
        table.enumerateAvailableRowViews { rowView, row in
            rowView.needsDisplay = true
            rowView.displayIfNeeded()
            if let cell = self.table.view(atColumn: 0, row: row, makeIfNecessary: false) {
                cell.needsDisplay = true
                cell.displayIfNeeded()
            }
        }
        table.needsDisplay = true
        table.displayIfNeeded()
    }
    #endif

    private func refresh(_ id: String?, hoverAnimated: Bool = true) {
        guard let id, let row = rowIndexByID[id] else { return }
        if let rowView = table.rowView(atRow: row, makeIfNecessary: false) as? PaletteTableRowView {
            rowView.isPaletteSelected = id == selectedID
            rowView.setHovered(id == hoveredID, animated: hoverAnimated)
        }
        (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? PaletteRowCell)?.setSelected(id == selectedID)
    }

    // MARK: Mouse

    private func boundsChanged() {
        // Scrolling moves rows under a still pointer; re-hit-test so hover
        // follows the pointer, not the row it was over before the scroll.
        guard let window else { return }
        let point = table.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if table.visibleRect.contains(point) { updateHover(at: point) }
    }

    private func updateHover(at point: NSPoint, pointerMoved: Bool = false) {
        let covered = isCovered?(table.convert(point, to: nil)) ?? false
        let row = covered ? -1 : table.row(at: point)
        let id: String? = if rows.indices.contains(row), case .item(let item) = rows[row] { item.id } else { nil }
        if pointerMoved, let onPointerMove { onPointerMove(id) } else { onHover?(id) }
    }

    private func itemID(at row: Int) -> String? {
        guard rows.indices.contains(row), case .item(let item) = rows[row] else { return nil }
        return item.id
    }

    private func activate(row: Int) {
        guard rows.indices.contains(row), case .item(let item) = rows[row], item.item.isEnabled else { return }
        onActivate?(item.id)
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    /// The first header's height, a later header's and a result row's (``tableView(_:heightOfRow:)``).
    private var rowHeights: [CGFloat] { [PaletteLayout.firstHeaderRowHeight, PaletteLayout.headerRowHeight, PaletteLayout.rowHeight] }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header(_, let isFirst) = rows[row] { return isFirst ? PaletteLayout.firstHeaderRowHeight : PaletteLayout.headerRowHeight }
        return PaletteLayout.rowHeight
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("palette.rowView")
        let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? PaletteTableRowView ?? {
            let view = PaletteTableRowView()
            view.identifier = identifier
            return view
        }()
        style(view, row: row)
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        cellsAsked += 1
        let cell: NSView = switch rows[row] {
        case .header:
            tableView.makeView(withIdentifier: PaletteSectionHeaderCell.identifier, owner: nil) as? PaletteSectionHeaderCell
                ?? PaletteSectionHeaderCell()
        case .item:
            tableView.makeView(withIdentifier: PaletteRowCell.identifier, owner: nil) as? PaletteRowCell
                ?? PaletteRowCell(frame: .zero)
        }
        _ = fill(cell, row: row)
        return cell
    }
}

/// Table that never takes keyboard focus (the search field keeps it) and
/// reports pointer movement and clicks by row. A click runs its row on the press;
/// a middle-click closes its row on the release over the row it went down on, as
/// the tab strip's does.
final class PaletteTableView: NSTableView {
    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseExited: (() -> Void)?
    var onClick: ((Int) -> Void)?
    var onMiddleDown: ((Int) -> Void)?
    var onMiddleClick: ((Int) -> Void)?
    /// The row a middle press went down on.
    private var middlePressRow: Int?
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?()
    }

    /// A press runs the row under the pointer at once (Lawrence 2026-10-19: "mouse down to
    /// immediately open", Cmd+P rows included); the release runs nothing more. A press off every
    /// visible row (a row scrolled under the search bar or footer) runs nothing.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point) else { return }
        let index = row(at: point)
        guard index >= 0 else { return }
        let rect = rect(ofRow: index)
        onMouseMoved?(NSPoint(x: rect.midX, y: rect.midY))
        onClick?(index)
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
        middlePressRow = visibleRow(at: event)
        if let middlePressRow { onMiddleDown?(middlePressRow) }
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        defer { middlePressRow = nil }
        if let index = visibleRow(at: event), index == middlePressRow { onMiddleClick?(index) }
    }

    /// The visible row under `event`'s pointer, nil off every visible row.
    private func visibleRow(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point) else { return nil }
        let index = row(at: point)
        return index >= 0 ? index : nil
    }
}

/// Section title row, as Yab's (yab-palette-spec.md 5): system 12, regular, the muted ink, not uppercase, its text 16
/// from the card's edge and 6 above the first row under it.
final class PaletteSectionHeaderCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("palette.header")
    private let label = PaletteText.label(PaletteLayout.headerFont, tone: .secondary)

    var title: String {
        get { label.stringValue }
        set {
            label.refreshFont()
            label.stringValue = newValue
        }
    }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        let height = PaletteText.height(label)
        // The text's ink at the gutter; the frame starts its cell's inset before it. Unflipped: y is the room below.
        let inset = PaletteText.textInset(label)
        let x = PaletteLayout.gutter - inset
        label.frame = pixelAligned(NSRect(x: x, y: PaletteLayout.headerBottom, width: max(0, bounds.width - x - PaletteLayout.gutter + inset), height: height))
    }
}
