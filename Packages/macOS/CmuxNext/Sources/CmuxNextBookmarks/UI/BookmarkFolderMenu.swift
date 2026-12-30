public import AppKit
import CmuxNextDesign

/// A folder as an `NSMenu` (bar folders, the overflow chevron, Other
/// Bookmarks). Submenus fill when they open, so a large tree costs nothing
/// until the user walks into it.
@MainActor
public final class BookmarkFolderMenu: NSObject, NSMenuDelegate {
    private weak var source: (any BookmarksBarSource)?
    private let folder: String
    /// Nodes listed before the folder's own children (the overflow menu's hidden bar items).
    private let leading: [BookmarkNode]
    private struct RenderedItem {
        let node: BookmarkNode
        let hadFavicon: Bool
        weak var favicon: NSImage?
    }

    private var children: [BookmarkFolderMenu] = []
    private var appliedItems: [RenderedItem]?
    private var appliedExpectedCount = 0
    private var appliedLocale: String?
    private(set) var rebuildCount = 0
    public let menu: NSMenu

    public init(source: any BookmarksBarSource, folder: String, title: String, leading: [BookmarkNode] = [], includeChildren: Bool = true) {
        self.source = source
        self.folder = includeChildren ? folder : ""
        self.leading = leading
        menu = NSMenu(title: title)
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        guard let source else {
            if !menu.items.isEmpty || appliedItems != nil {
                menu.removeAllItems()
                children.removeAll()
                appliedItems = nil
                appliedExpectedCount = 0
                appliedLocale = nil
            }
            return
        }
        let folderChildren = folder.isEmpty ? [] : source.bookmarkChildren(of: folder)
        let nodes = leading + folderChildren
        let favicons = nodes.map { source.favicon(for: $0) }
        let locale = Locale.current.identifier
        if let appliedItems,
           appliedLocale == locale,
           menu.items.count == appliedExpectedCount,
           appliedItems.count == nodes.count,
           zip(appliedItems, zip(nodes, favicons)).allSatisfy({ $0.0.node == $0.1.0 && $0.0.hadFavicon == ($0.1.1 != nil) && $0.0.favicon === $0.1.1 }) {
            return
        }
        menu.removeAllItems()
        children.removeAll()
        for (node, favicon) in zip(nodes, favicons) {
            menu.addItem(item(for: node, favicon: favicon, source: source))
        }
        let urlCount = folderChildren.reduce(into: 0) { count, node in
            if !node.isFolder { count += 1 }
        }
        if nodes.isEmpty {
            let empty = NSMenuItem(title: BookmarkStrings.emptyFolder, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else if urlCount > 1 {
            menu.addItem(.separator())
            let all = NSMenuItem(title: BookmarkStrings.openAll(urlCount), action: #selector(openAll(_:)), keyEquivalent: "")
            all.target = self
            // The bookmark rows above it carry their icons: without one it starts an empty icon slot in.
            all.image = NSImage.menuSymbol("square.on.square")
            menu.addItem(all)
        }
        appliedItems = zip(nodes, favicons).map { RenderedItem(node: $0.0, hadFavicon: $0.1 != nil, favicon: $0.1) }
        appliedExpectedCount = menu.items.count
        appliedLocale = locale
        rebuildCount += 1
    }

    private func item(for node: BookmarkNode, favicon: NSImage?, source: any BookmarksBarSource) -> NSMenuItem {
        let item = NSMenuItem(title: Self.menuTitle(node.displayTitle), action: nil, keyEquivalent: "")
        item.image = favicon
        item.representedObject = node.id
        item.toolTip = node.url.map { "\(node.displayTitle)\n\($0.absoluteString)" }
        if node.isFolder {
            let child = BookmarkFolderMenu(source: source, folder: node.id, title: node.displayTitle)
            children.append(child)
            item.submenu = child.menu
        } else {
            item.target = self
            item.action = #selector(open(_:))
        }
        return item
    }

    @objc private func open(_ sender: NSMenuItem) {
        guard let source, let id = sender.representedObject as? String,
              let node = (leading + source.bookmarkChildren(of: folder)).first(where: { $0.id == id }) else { return }
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        source.open(node, disposition: .from(flags))
    }

    @objc private func openAll(_ sender: NSMenuItem) {
        source?.openAll(in: folder)
    }

    /// Long titles are cut in the middle of a menu, not at the screen edge.
    static func menuTitle(_ title: String) -> String {
        guard title.count > 60 else { return title }
        return String(title.prefix(57)) + "…"
    }
}
