import AppKit
import CmuxNextDesign
import CmuxNextCompat
import CmuxVisibleRows

/// The result list: an `NSTableView` with reused row views. Only visible
/// rows exist. New results update the rows on screen in place without
/// animation (no flicker, ``setSections(_:)``); selection and hover update
/// just the affected row views.
/// Rows that keep their ids move by id, and a mounted kept row is configured
/// again only when what it draws changed.
final class PaletteListView: OverlayScrollView, NSTableViewDataSource, NSTableViewDelegate {
    enum DisplayRow {
        case header(String)
        case item(PaletteRow)

        var isHeader: Bool {
            if case .header = self { return true }
            return false
        }

        /// What the row shows: its result's id, or its header's title.
        var key: String {
            switch self {
            case .header(let title): "header:" + title
            case .item(let row): row.id
            }
        }
    }

    /// Cells the table asked the data source for (`tableView(_:viewFor:row:)`): a row it made or took again.
    /// An update in place asks for none for the rows it keeps.
    private(set) var cellsAsked = 0
    /// Each row's stable id (an item's id, a header's section id), by row.
    private var rowKeys: [String] = []
    /// The toggle style rows were configured in (a change configures every mounted row again).
    private var appliedToggleStyle = PaletteTunables.toggleStyle.value
    /// Rows configured (`viewFor`), heights asked (`heightOfRow`) and results read (`setSections`): the
    /// visible-rows contract (`PaletteListVisibleRowsTests`).
    let listWork = ListWorkMeter()

    var onHover: ((String?) -> Void)?
    /// The pointer moved over the list (hover after a real mouse move, not a scroll).
    var onPointerMove: ((String?) -> Void)?
    var onActivate: ((String) -> Void)?
    /// A middle-click on a row: close it, as Cmd-W does (Tab Search: the row's tab).
    var onMiddleClick: ((String) -> Void)?

    /// Internal for the render count tests.
    private let table = PaletteTableView()
    /// The table, for tests that read its rows.
    var shownTable: NSTableView { table }
    /// The row a middle press went down on (`onMiddleClick`).
    private var middlePressID: String?
    private var rows: [DisplayRow] = []
    private var rowIndexByID: [String: Int] = [:]
    /// The header and result row heights the table holds (``rowHeights``): rows kept in place keep theirs, so
    /// results set under other heights (a settings change no text size or window size follows) reload.
    private var heldHeights: [CGFloat] = []
    /// The row ids the table holds, in order (``apply(from:oldRows:)``).
    private var heldKeys: [String] = []
    private var selectedID: String?
    private var hoveredID: String?
    /// No rubber band while every result fits.
    private var scrollFit: ScrollFitElasticity?

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = true
        // The sidebar's thin knob on no track: the stock scroller drew a gray track on a Mac set to
        // show legacy scroll bars and took its width from every row (Lawrence 2026-11-15).
        SystemScrollers.followThin(self)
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

    /// Applies new results by stable id: rows that left are removed, new or moved rows are
    /// inserted, and a kept row is configured again only when it is mounted and what it draws
    /// changed. A keystroke that keeps the visible rows configures none of them, and the table
    /// asks the heights of inserted rows only, at 100 results as at 10,000.
    func setSections(_ sections: [PaletteResultSection]) {
        var rows: [DisplayRow] = []
        var keys: [String] = []
        var index: [String: Int] = [:]
        for section in sections {
            if !section.title.isEmpty { rows.append(.header(section.title)) }
            if !section.title.isEmpty { keys.append(Self.headerKey(section.id)) }
            for row in section.rows {
                index[row.id] = rows.count
                rows.append(.item(row))
                keys.append(row.id)
            }
        }
        // The model hands every result each version: mapping them to rows and ids is the one pass over N
        // (an index update; no row is configured or measured for it). The diff adds the ids it hashed.
        listWork.walked(rows.count)
        let shown = self.rows, heights = rowHeights
        let toggleStyle = PaletteTunables.toggleStyle.value
        self.rows = rows
        rowKeys = keys
        rowIndexByID = index
        // A new toggle style draws every row again.
        if toggleStyle != appliedToggleStyle { heldHeights = [] }
        if heights != heldHeights || !updateInPlace(from: shown) { table.reloadData() }
        heldHeights = heights
        heldKeys = keys
        appliedToggleStyle = toggleStyle
        syncTableSelection()
        // Size the table now, not at the next display, so the rubber band
        // matches the new results before the next scroll event.
        table.tile()
    }

    /// Moves the table from `oldKeys` to `rowKeys` in place (`ListIDDiff`); false when a full reload is
    /// the same work (nothing kept) or a changed key repeats.
    private func apply(from oldKeys: [String], oldRows: [DisplayRow]) -> Bool {
        guard let diff = ListIDDiff.between(oldKeys, rowKeys) else { return false }
        listWork.walked(diff.hashed)
        if !diff.removed.isEmpty || !diff.inserted.isEmpty {
            // No animation: rows land in place, as a reload drew them.
            table.beginUpdates()
            // Removals name old rows; insertions name the rows' final places.
            if !diff.removed.isEmpty { table.removeRows(at: IndexSet(diff.removed), withAnimation: []) }
            if !diff.inserted.isEmpty { table.insertRows(at: IndexSet(diff.inserted), withAnimation: []) }
            table.endUpdates()
        }
        // A kept row that is mounted is configured again only if what it draws changed.
        var mounted: [Int] = []
        table.enumerateAvailableRowViews { _, row in mounted.append(row) }
        let changed = diff.rowsToReconfigure(mounted) { old, new in !Self.drawsSame(oldRows[old], rows[new]) }
        if !changed.isEmpty { table.reloadData(forRowIndexes: IndexSet(changed), columnIndexes: IndexSet(integer: 0)) }
        return true
    }

    /// Shows `rows` in the rows the table has, when they keep the shape of `shown` (a header where a header was, a
    /// result where a result was, so every height stays): each row view and cell the table holds is configured again
    /// with its new row, as a reused one is, and rows past the old end are inserted or removed. False when the shape
    /// changed (the caller reloads). A reload took every row out of the table and made each one again, with its first
    /// layout: every palette open (its first frame, then the full list after it) paid that for rows it already showed.
    private func updateInPlace(from shown: [DisplayRow]) -> Bool {
        // By id first: kept ids move, and a kept row is configured only when it draws differently.
        if apply(from: heldKeys, oldRows: shown) { return true }
        let kept = min(shown.count, rows.count)
        guard kept > 0, table.numberOfRows == shown.count,
              (0..<kept).allSatisfy({ shown[$0].isHeader == rows[$0].isHeader }) else { return false }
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
        case .header(let title):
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
        heldKeys = rowKeys
        syncTableSelection()
    }

    func relayoutRows() {
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        heldHeights = rowHeights
    }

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
        let row = table.row(at: point)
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

    /// A header's height and a result row's (``tableView(_:heightOfRow:)``).
    private var rowHeights: [CGFloat] { [PaletteLayout.headerRowHeight, PaletteLayout.rowHeight] }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        listWork.laidOut()
        if case .header = rows[row] { return PaletteLayout.headerRowHeight }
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
        listWork.configured()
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

extension PaletteListView: VisibleRowsList {
    /// The table's row views, shown and parked for reuse.
    var rowViewsAlive: Int { table.subviews.count { $0 is NSTableRowView } }
}
