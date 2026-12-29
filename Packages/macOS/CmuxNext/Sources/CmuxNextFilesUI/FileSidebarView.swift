import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextFiles

/// The Files sidebar: Favorites and Locations in a source-list table.
///
/// Rows are value snapshots (``FileSidebarRow``) and the view talks back
/// through ``FileSidebarActions``; it never holds the sidebar model. Drop a
/// folder between Favorites to add it (or move it, for a Favorite dragged
/// within the list); drop items onto a row to copy or move them there.
@MainActor
final class FileSidebarView: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let view: NSView
    private let scroll = OverlayScrollView()
    private let table = FileTableView()
    private let actions: FileSidebarActions
    private var rows: [FileSidebarRow] = []
    private var current: URL?
    private var applying = false
    private var fontScale = Typography.userScale
    private var indexByStandardizedURL: [URL: Int] = [:]
    private var favoriteRange: ClosedRange<Int>?
    private(set) var indexBuildCount = 0
    private(set) var selectionWriteCount = 0
    /// The current drag's files and whether all are folders, read once per drag (`draggingSequenceNumber`):
    /// the table asks `validateDrop` on every pointer move, and its pasteboard never changes mid-drag.
    private var dragFiles: (sequence: Int, urls: [URL], allFolders: Bool)?

    init(actions: FileSidebarActions) {
        self.actions = actions
        view = scroll
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("place"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.rowHeight = 24
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.menuProvider = { [weak self] row in self?.menu(for: row) }
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        table.setDraggingSourceOperationMask([.copy, .link], forLocal: false)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
    }

    private func rebuildRowIndex() {
        var map = [URL: Int](minimumCapacity: rows.count)
        var firstFavorite: Int?
        var lastFavorite: Int?
        for (index, row) in rows.enumerated() {
            if let url = row.url?.standardizedFileURL, map[url] == nil {
                map[url] = index
            }
            if case .favorite = row {
                if firstFavorite == nil { firstFavorite = index }
                lastFavorite = index
            }
        }
        indexByStandardizedURL = map
        favoriteRange = if let firstFavorite, let lastFavorite { firstFavorite...lastFavorite } else { nil }
        indexBuildCount += 1
    }

    /// Shows these rows, highlighting the one at `folder`.
    func show(_ rows: [FileSidebarRow], current folder: URL) {
        let rowsChanged = rows != self.rows
        if rowsChanged {
            self.rows = rows
            rebuildRowIndex()
            table.reloadData()
        }
        if fontScale != Typography.userScale {
            fontScale = Typography.userScale
            table.enumerateAvailableRowViews { [actions] view, index in
                guard rows.indices.contains(index) else { return }
                for case let cell as FileSidebarCell in view.subviews { cell.show(rows[index], eject: actions.eject) }
            }
        }
        let nextCurrent = folder.standardizedFileURL
        current = nextCurrent
        let targetIndex = indexByStandardizedURL[nextCurrent]
        let expectedSelection = targetIndex.map { IndexSet(integer: $0) } ?? IndexSet()
        guard rowsChanged || table.selectedRowIndexes != expectedSelection else { return }
        applying = true
        if let index = targetIndex {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        applying = false
        selectionWriteCount += 1
    }

    @objc private func clicked() {
        guard let row = table.clickedRowIfValid, rows.indices.contains(row), let url = rows[row].url else { return }
        actions.open(url)
    }

    private func menu(for row: Int) -> NSMenu? {
        guard rows.indices.contains(row) else { return nil }
        let menu = NSMenu()
        switch rows[row] {
        case .favorite(let url, _, _):
            menu.addItem(menuItem(FilesStrings.removeFromSidebar) { [actions] in actions.remove(url) })
        case .volume(let volume, _) where volume.isEjectable:
            menu.addItem(menuItem(FilesStrings.eject) { [actions] in actions.eject(volume) })
        default:
            return nil
        }
        return menu
    }

    private func menuItem(_ title: String, run: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(menuFired(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = run
        return item
    }

    @objc private func menuFired(_ item: NSMenuItem) { (item.representedObject as? () -> Void)?() }

    // MARK: Data source

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        applying || rows[row].url != nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: FileSidebarCell.identifier, owner: nil) as? FileSidebarCell)
            ?? FileSidebarCell()
        cell.show(rows[row]) { [actions] volume in actions.eject(volume) }
        return cell
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard case .favorite(let url, _, _) = rows[row] else { return nil }
        return url as NSURL
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        let (urls, allFolders) = dragFiles(info)
        guard !urls.isEmpty else { return [] }
        if operation == .on, rows.indices.contains(row), rows[row].url != nil {
            return info.draggingSourceOperationMask.contains(.move) ? .move : .copy
        }
        // Between rows: only inside Favorites, and only folders.
        guard let range = favoriteRange, (range.lowerBound...(range.upperBound + 1)).contains(row),
              allFolders else { return [] }
        return .link
    }

    /// The drag's file URLs and whether every one is a folder: one pasteboard read and one stat per file per
    /// drag, not per pointer move (perf-hot: drag-frame).
    private func dragFiles(_ info: any NSDraggingInfo) -> (urls: [URL], allFolders: Bool) {
        if let dragFiles, dragFiles.sequence == info.draggingSequenceNumber { return (dragFiles.urls, dragFiles.allFolders) }
        let urls = FilePasteboard.fileURLs(info.draggingPasteboard)
        let allFolders = urls.allSatisfy(\.hasDirectoryPath) || urls.allSatisfy(Self.isFolder)
        dragFiles = (info.draggingSequenceNumber, urls, allFolders)
        return (urls, allFolders)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = FilePasteboard.fileURLs(info.draggingPasteboard)
        dragFiles = nil
        if dropOperation == .on, rows.indices.contains(row), let target = rows[row].url {
            let flags = NSEvent.modifierFlags
            actions.drop(urls, target, flags.contains(.option), flags.contains(.command))
            return true
        }
        let favorites = rows.compactMap { row -> URL? in if case .favorite(let url, _, _) = row { url } else { nil } }
        let firstFavorite = rows.firstIndex { if case .favorite = $0 { return true } else { return false } } ?? row
        var slot = row - firstFavorite
        for url in urls {
            // A Favorite dragged further down leaves a gap above its drop slot.
            if let from = favorites.firstIndex(where: { $0.path == url.path }), from < slot { slot -= 1 }
            actions.add(url, slot)
            slot += 1
        }
        return true
    }

    private static func isFolder(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}
