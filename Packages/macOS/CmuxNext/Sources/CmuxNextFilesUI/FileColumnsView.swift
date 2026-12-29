import AppKit
import CmuxNextCompat
import CmuxNextFiles

/// The column layout: Miller columns over `NSBrowser`, one column per folder
/// from `/` to the folder shown. Columns list off the main actor: a column
/// whose folder is not read yet shows empty and fills when the listing lands.
@MainActor
final class FileColumnsView: NSObject, FileContentView, NSBrowserDelegate {
    let view: NSView
    var focusView: NSView { browser }
    private let browser = FileBrowserControl()
    private let actions: FilesPaneActions
    private let icons: FileIconProvider
    private let lister: any DirectoryListing
    private var listings: [String: [FileColumnNode]] = [:]
    private var loading: Set<String> = []
    /// Bounded per-instance 16x16 icon cache keyed by the provider's raw `NSImage` identity (keeping `raw` alive prevents address reuse).
    private(set) var sizedIcons: [ObjectIdentifier: (raw: NSImage, sized: NSImage)] = [:]
    private static let maxSizedIcons = 128
    private let root = FileColumnNode(entry: FileEntry(url: URL(fileURLWithPath: "/"), kind: .folder))
    private var showsHidden = false
    private var applying = false
    private var appliedListing: (path: String, entries: [FileEntry])?
    private(set) var listingBuildCount = 0
    private(set) var iconCopyCount = 0

    init(actions: FilesPaneActions, icons: FileIconProvider, lister: any DirectoryListing) {
        self.actions = actions
        self.icons = icons
        self.lister = lister
        view = browser
        super.init()
        browser.delegate = self
        browser.target = self
        browser.action = #selector(clicked)
        browser.doubleAction = #selector(doubleClicked)
        browser.allowsMultipleSelection = true
        browser.hasHorizontalScroller = true
        browser.separatesColumns = true
        browser.columnResizingType = .userColumnResizing
        browser.minColumnWidth = 180
        browser.isTitled = false
        browser.keyHandler = { [weak self] event in self?.actions.key(event) ?? false }
    }

    /// Whether columns list hidden items (follows the pane's Cmd+Shift+. toggle).
    func setShowsHidden(_ value: Bool) {
        guard value != showsHidden else { return }
        showsHidden = value
        listings.removeAll()
        appliedListing = nil
        browser.loadColumnZero()
    }

    func show(_ entries: [FileEntry], of folder: URL, selection: Set<String>) {
        let folderPath = folder.standardizedFileURL.path
        if appliedListing?.path != folderPath || appliedListing?.entries != entries || listings[folderPath] == nil {
            listings[folderPath] = FileSortOrder().sorted(entries).map(FileColumnNode.init)
            appliedListing = (folderPath, entries)
            listingBuildCount += 1
        }
        var path = folderPath
        if selection.count == 1, let name = selection.first { path = (path as NSString).appendingPathComponent(name) }
        guard browser.path() != path else { return }
        applying = true
        browser.setPath(path)
        applying = false
    }

    func reveal(_ name: String) {}
    func beginRename(_ name: String) {}

    /// A click that leaves no selection sends the action with selectedColumn -1 (#24776): the
    /// checked accessors (CmuxNextCompat) answer nil there instead of raising.
    @objc private func clicked() {
        guard !applying, let node = browser.selectedItemIfValid as? FileColumnNode else { return }
        actions.browse(node.entry.url)
    }

    @objc private func doubleClicked() {
        guard let node = browser.clickedItemIfValid as? FileColumnNode else { return }
        if node.entry.kind != .folder { actions.activate(node.entry) }
    }

    private func children(of node: FileColumnNode) -> [FileColumnNode] {
        let path = node.entry.url.standardizedFileURL.path
        if let listed = listings[path] { return listed }
        guard !loading.contains(path) else { return [] }
        loading.insert(path)
        let url = node.entry.url
        let hidden = showsHidden
        Task { [weak self, lister] in
            let entries = (try? await lister.list(url)) ?? []
            guard let self else { return }
            self.loading.remove(path)
            if self.appliedListing?.path == path { self.appliedListing = nil }
            self.listings[path] = FileSortOrder().sorted(entries.filter { hidden || !$0.isHidden }).map(FileColumnNode.init)
            guard self.browser.lastColumn >= 0 else { return }
            for column in 0...self.browser.lastColumn where self.browser.parentForItems(inColumn: column) as? FileColumnNode === node {
                self.browser.reloadColumn(column)
            }
        }
        return []
    }

    // MARK: NSBrowserDelegate (item-based)

    func rootItem(for browser: NSBrowser) -> Any? { root }

    func browser(_ browser: NSBrowser, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? FileColumnNode, node.entry.kind == .folder else { return 0 }
        return children(of: node).count
    }

    func browser(_ browser: NSBrowser, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? FileColumnNode else { return root }
        let list = children(of: node)
        return index < list.count ? list[index] : root
    }

    func browser(_ browser: NSBrowser, isLeafItem item: Any?) -> Bool {
        (item as? FileColumnNode)?.entry.kind != .folder
    }

    func browser(_ browser: NSBrowser, objectValueForItem item: Any?) -> Any? {
        (item as? FileColumnNode)?.entry.name
    }

    func sizedIcon(for entry: FileEntry) -> NSImage? {
        let raw = icons.icon(for: entry)
        let key = ObjectIdentifier(raw)
        if let cached = sizedIcons[key] { return cached.sized }
        guard let copy = raw.copy() as? NSImage else { return nil }
        copy.size = NSSize(width: 16, height: 16)
        if sizedIcons.count >= Self.maxSizedIcons { sizedIcons.removeAll(keepingCapacity: true) }
        sizedIcons[key] = (raw, copy)
        iconCopyCount += 1
        return copy
    }

    func browser(_ browser: NSBrowser, willDisplayCell cell: Any, atRow row: Int, column: Int) {
        guard let cell = cell as? NSBrowserCell, let node = browser.item(ifValidRow: row, inColumn: column) as? FileColumnNode else { return }
        let image = sizedIcon(for: node.entry)
        if cell.image !== image { cell.image = image }
    }
}

/// One item of the column view (`NSBrowser` needs stable object items).
final class FileColumnNode: NSObject {
    let entry: FileEntry
    init(entry: FileEntry) { self.entry = entry }
}
