import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextFiles

/// The list layout: an `NSTableView` with Name, Date Modified, Size and Kind
/// columns. Only visible rows have views (the table reuses cells), so a
/// 100 000-item folder scrolls like a 100-item one.
@MainActor
final class FileListView: NSObject, FileContentView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    let view: NSView
    var focusView: NSView { table }
    private let scroll = OverlayScrollView()
    private let table = FileTableView()
    private let actions: FilesPaneActions
    private let icons: FileIconProvider
    private var entries: [FileEntry] = []
    private var folder: URL?
    private var applyingSelection = false
    private var renaming: FileEntry?
    private var displayedFont = Typography.body
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()
    private struct DateKey: Hashable {
        let second: Int64
        let day: Int
        let localeID: String
        let timeZoneID: String
    }
    private static let maxFormattedEntries = 512
    private var indexByName: [String: Int]?
    private var appliedSelection: (selection: Set<String>, rows: IndexSet)?
    private var sizeStrings: [Int64: String] = [:]
    private var sizeOrder: [Int64] = []
    private var sizeOrderHead = 0
    private var dateStrings: [DateKey: String] = [:]
    private var dateOrder: [DateKey] = []
    private var dateOrderHead = 0
    private(set) var selectionResolveCount = 0
    private(set) var sizeFormatCount = 0
    private(set) var dateFormatCount = 0

    init(actions: FilesPaneActions, icons: FileIconProvider) {
        self.actions = actions
        self.icons = icons
        view = scroll
        super.init()
        for (id, title, width) in [("name", FilesStrings.columnName, 280.0), ("modified", FilesStrings.columnModified, 170.0),
                                   ("size", FilesStrings.columnSize, 80.0), ("kind", FilesStrings.columnKind, 140.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            table.addTableColumn(column)
        }
        table.style = .fullWidth
        table.rowHeight = 22
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.keyHandler = { [weak self] event in self?.actions.key(event) ?? false }
        table.menuProvider = { [weak self] row in
            guard let self else { return nil }
            return self.actions.menu(row >= 0 && row < self.entries.count ? self.entries[row] : nil)
        }
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        // Both bars thin, on no track, and no header corner (SystemScrollers.follow).
        SystemScrollers.follow(scroll)
    }

    private func indexMap() -> [String: Int] {
        if let indexByName { return indexByName }
        var map = [String: Int](minimumCapacity: entries.count)
        for (row, entry) in entries.enumerated() where map[entry.name] == nil {
            map[entry.name] = row
        }
        indexByName = map
        return map
    }

    func formattedSize(for bytes: Int64) -> String {
        if let cached = sizeStrings[bytes] { return cached }
        while sizeStrings.count >= Self.maxFormattedEntries, sizeOrderHead < sizeOrder.count {
            sizeStrings.removeValue(forKey: sizeOrder[sizeOrderHead])
            sizeOrderHead += 1
        }
        if sizeOrderHead >= Self.maxFormattedEntries {
            sizeOrder.removeFirst(sizeOrderHead)
            sizeOrderHead = 0
        }
        let formatted = Self.byteFormatter.string(fromByteCount: bytes)
        sizeStrings[bytes] = formatted
        sizeOrder.append(bytes)
        sizeFormatCount += 1
        return formatted
    }

    func formattedDate(for date: Date) -> String {
        let tz = TimeZone.current
        let day = Int((Date().timeIntervalSinceReferenceDate + Double(tz.secondsFromGMT())) / 86_400)
        let key = DateKey(second: Int64(date.timeIntervalSince1970.rounded(.towardZero)), day: day,
                          localeID: Locale.current.identifier, timeZoneID: tz.identifier)
        if let cached = dateStrings[key] { return cached }
        while dateStrings.count >= Self.maxFormattedEntries, dateOrderHead < dateOrder.count {
            dateStrings.removeValue(forKey: dateOrder[dateOrderHead])
            dateOrderHead += 1
        }
        if dateOrderHead >= Self.maxFormattedEntries {
            dateOrder.removeFirst(dateOrderHead)
            dateOrderHead = 0
        }
        let formatted = Self.dateFormatter.string(from: date)
        dateStrings[key] = formatted
        dateOrder.append(key)
        dateFormatCount += 1
        return formatted
    }

    func show(_ entries: [FileEntry], of folder: URL, selection: Set<String>) {
        let sameRows = self.folder == folder && self.entries.count == entries.count && self.entries == entries
        self.entries = entries
        self.folder = folder
        if !sameRows {
            indexByName = nil
            appliedSelection = nil
            table.reloadData()
        }
        let font = Typography.body
        if displayedFont != font {
            displayedFont = font
            table.enumerateAvailableRowViews { row, _ in
                for case let cell as NSTableCellView in row.subviews {
                    cell.textField?.font = font
                    cell.textField?.currentEditor()?.font = font
                }
            }
        }
        applySelection(selection, sameRows: sameRows)
    }

    private func applySelection(_ selection: Set<String>, sameRows: Bool) {
        if sameRows, let cached = appliedSelection, cached.selection == selection, table.selectedRowIndexes == cached.rows {
            return
        }
        var rows = IndexSet()
        if !selection.isEmpty {
            let map = indexMap()
            for name in selection {
                if let row = map[name] { rows.insert(row) }
            }
        }
        appliedSelection = (selection, rows)
        selectionResolveCount += 1
        guard rows != table.selectedRowIndexes else { return }
        applyingSelection = true
        table.selectRowIndexes(rows, byExtendingSelection: false)
        applyingSelection = false
        if let last = rows.last { table.scrollRowToVisible(last) }
    }

    func reveal(_ name: String) {
        guard let row = indexMap()[name] else { return }
        table.scrollRowToVisible(row)
    }

    func beginRename(_ name: String) {
        guard let row = indexMap()[name],
              let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
              let field = cell.textField else { return }
        renaming = entries[row]
        field.isEditable = true
        field.delegate = self
        table.window?.makeFirstResponder(field)
        // Select the name without its extension, as Finder does.
        let stem = (name as NSString).deletingPathExtension
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem.isEmpty ? name : stem).utf16.count)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let entry = renaming else { return }
        renaming = nil
        field.isEditable = false
        let movement = (notification.userInfo?["NSTextMovement"] as? Int) ?? 0
        let newName = field.stringValue
        if movement == NSTextMovement.cancel.rawValue || newName == entry.name {
            field.stringValue = entry.name
        } else {
            actions.rename(entry, newName)
        }
        table.window?.makeFirstResponder(table)
    }

    @objc private func doubleClicked() {
        guard let row = table.clickedRowIfValid, row < entries.count else { return }
        actions.activate(entries[row])
    }

    // MARK: Data source and delegate

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, row < entries.count else { return nil }
        let entry = entries[row]
        let id = column.identifier
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? Self.makeCell(id, icon: id.rawValue == "name")
        let bodyFont = Typography.body
        if cell.textField?.font != bodyFont { cell.textField?.font = bodyFont }
        switch id.rawValue {
        case "name":
            if cell.textField?.stringValue != entry.name { cell.textField?.stringValue = entry.name }
            let icon = icons.icon(for: entry)
            if cell.imageView?.image !== icon { cell.imageView?.image = icon }
            let alpha: CGFloat = entry.isHidden ? 0.55 : 1
            if cell.alphaValue != alpha { cell.alphaValue = alpha }
        case "modified":
            let text = formattedDate(for: entry.modified)
            if cell.textField?.stringValue != text { cell.textField?.stringValue = text }
        case "size":
            let text = entry.kind == .file ? formattedSize(for: entry.size) : "--"
            if cell.textField?.stringValue != text { cell.textField?.stringValue = text }
        default:
            let text = icons.kind(for: entry)
            if cell.textField?.stringValue != text { cell.textField?.stringValue = text }
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applyingSelection else { return }
        let names = Set(table.selectedRowIndexes.compactMap { $0 < entries.count ? entries[$0].name : nil })
        let cursorRow = table.selectedRow
        actions.select(names, cursorRow >= 0 && cursorRow < entries.count ? entries[cursorRow].name : nil)
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = tableView.sortDescriptors.first, let key = first.key else { return }
        let field = FileSortOrder.Field(rawValue: key) ?? .name
        actions.sort(FileSortOrder(field: field, ascending: first.ascending))
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row < entries.count else { return nil }
        return entries[row].url as NSURL
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        if dropOperation == .on, row < entries.count, entries[row].kind == .folder { return Self.operation(info) }
        tableView.setDropRow(-1, dropOperation: .on)
        return Self.operation(info)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = FilePasteboard.fileURLs(info.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        let target = dropOperation == .on && row >= 0 && row < entries.count && entries[row].kind == .folder ? entries[row].url : nil
        let flags = NSEvent.modifierFlags
        actions.drop(urls, target, flags.contains(.option), flags.contains(.command))
        return true
    }

    private static func operation(_ info: any NSDraggingInfo) -> NSDragOperation {
        let flags = NSEvent.modifierFlags
        if flags.contains(.option) { return .copy }
        if flags.contains(.command) { return .move }
        return info.draggingSourceOperationMask.contains(.move) ? .move : .copy
    }

    private static func makeCell(_ id: NSUserInterfaceItemIdentifier, icon: Bool) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let field = NSTextField(labelWithString: "")
        field.font = Typography.body
        field.lineBreakMode = .byTruncatingMiddle
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        cell.textField = field
        var constraints = [field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                           field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2)]
        if icon {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            constraints += [image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                            image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16),
                            field.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6)]
        } else {
            field.textColor = .secondaryLabelColor
            constraints.append(field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }
}
