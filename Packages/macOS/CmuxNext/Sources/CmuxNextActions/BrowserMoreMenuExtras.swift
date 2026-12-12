public import AppKit
import Foundation
import ObjectiveC

/// A recently closed browser tab or multi-tab closed container for `History ▸ Recent Tabs`.
public struct BrowserMoreMenuRecentEntry: Sendable {
    public struct Tab: Sendable {
        public var title: String
        public var url: String
        public var profileID: String?

        public init(title: String, url: String, profileID: String? = nil) {
            self.title = title
            self.url = url
            self.profileID = profileID
        }
    }

    public var historyID: String
    public var tabs: [Tab]

    public init(historyID: String, tabs: [Tab]) {
        self.historyID = historyID
        self.tabs = tabs
    }
}

/// A bookmark leaf or folder node supplied lazily to `Bookmarks ▸` in Browser More.
@MainActor
public struct BrowserMoreMenuBookmarkNode {
    public var id: String
    public var title: String
    public var url: URL?
    public var isFolder: Bool
    public var icon: NSImage?

    public init(id: String, title: String, url: URL? = nil, isFolder: Bool, icon: NSImage? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.isFolder = isFolder
        self.icon = icon
    }
}

extension ActionRegistry {
    private static let browserMoreMaxRecentItems = 8
    private static let browserMoreMaxInlineBookmarks = 20
    private static let browserMoreMaxTitleLength = 52

    /// Builds live `History ▸` (Recent Tabs with favicons and multi-tab `N Tabs ▸` groups) and
    /// `Bookmarks ▸` (Bookmarks Bar items with favicons and lazy `Other Bookmarks ▸` folder) rows
    /// via `makeArgumentMenuItem` so every interactive row stays on the palette's one action path.
    public func makeBrowserMoreMenuExtras(
        recentClosed: [BrowserMoreMenuRecentEntry],
        favicon: @MainActor (String, String?) -> NSImage?,
        bookmarkProfile: String,
        barRootID: String,
        otherRootID: String,
        otherBookmarksTitle: String,
        emptyFolderTitle: String,
        openAllTitle: @escaping @MainActor (Int) -> String,
        bookmarkChildren: @escaping @MainActor (String) -> [BrowserMoreMenuBookmarkNode]
    ) -> BrowserMoreMenuExtras {
        let recent = makeRecentHistoryItems(recentClosed, favicon: favicon)
        let barNodes = bookmarkChildren(barRootID)
        let barItems = barNodes.prefix(Self.browserMoreMaxInlineBookmarks).compactMap {
            makeBookmarkMenuItem(for: $0, profile: bookmarkProfile, emptyFolderTitle: emptyFolderTitle,
                                 openAllTitle: openAllTitle, bookmarkChildren: bookmarkChildren)
        }
        let otherNodes = bookmarkChildren(otherRootID)
        let otherItem: NSMenuItem? = otherNodes.isEmpty ? nil : makeBookmarkFolderItem(
            title: otherBookmarksTitle, folderID: otherRootID, icon: rowIcon("folder"),
            profile: bookmarkProfile, emptyFolderTitle: emptyFolderTitle,
            openAllTitle: openAllTitle, bookmarkChildren: bookmarkChildren
        )
        return BrowserMoreMenuExtras(historyRecentItems: recent, bookmarkBarItems: barItems, otherBookmarksItem: otherItem)
    }

    private func makeRecentHistoryItems(_ entries: [BrowserMoreMenuRecentEntry],
                                        favicon: @MainActor (String, String?) -> NSImage?) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        for entry in entries {
            guard items.count < Self.browserMoreMaxRecentItems, !entry.tabs.isEmpty else { continue }
            if entry.tabs.count == 1, let only = entry.tabs.first {
                guard let item = makeArgumentMenuItem(
                    for: "history.reopen",
                    arguments: ["id": .string(entry.historyID)],
                    title: Self.truncatedMoreTitle(only.title)
                ) else { continue }
                item.image = favicon(only.url, only.profileID) ?? rowIcon("globe")
                if items.isEmpty {
                    item.keyEquivalent = "t"
                    item.keyEquivalentModifierMask = [.shift, .command]
                }
                items.append(item)
            } else {
                let groupTitle = BrowserMoreMenuStrings.closedTabsCount(entry.tabs.count)
                let sub = NSMenu(title: groupTitle)
                sub.autoenablesItems = true
                if let restoreAll = makeArgumentMenuItem(
                    for: "history.reopen",
                    arguments: ["id": .string(entry.historyID)],
                    title: BrowserMoreMenuStrings.restoreAllTabs
                ) {
                    restoreAll.image = rowIcon("arrow.uturn.backward")
                    sub.addItem(restoreAll)
                    sub.addItem(.separator())
                }
                for tab in entry.tabs {
                    var args: [String: ActionValue] = ["url": .string(tab.url)]
                    if let profileID = tab.profileID { args["profile"] = .string(profileID) }
                    guard let row = makeArgumentMenuItem(
                        for: "openBrowser",
                        arguments: args,
                        title: Self.truncatedMoreTitle(tab.title)
                    ) else { continue }
                    row.image = favicon(tab.url, tab.profileID) ?? rowIcon("globe")
                    sub.addItem(row)
                }
                guard !sub.items.isEmpty else { continue }
                let groupItem = NSMenuItem(title: groupTitle, action: nil, keyEquivalent: "")
                groupItem.image = rowIcon("macwindow")
                groupItem.submenu = sub
                items.append(groupItem)
            }
        }
        return items
    }

    fileprivate func makeBookmarkMenuItem(
        for node: BrowserMoreMenuBookmarkNode,
        profile: String,
        emptyFolderTitle: String,
        openAllTitle: @escaping @MainActor (Int) -> String,
        bookmarkChildren: @escaping @MainActor (String) -> [BrowserMoreMenuBookmarkNode]
    ) -> NSMenuItem? {
        let title = Self.truncatedMoreTitle(node.title)
        if node.isFolder {
            return makeBookmarkFolderItem(
                title: title, folderID: node.id, icon: node.icon ?? rowIcon("folder"),
                profile: profile, emptyFolderTitle: emptyFolderTitle,
                openAllTitle: openAllTitle, bookmarkChildren: bookmarkChildren
            )
        }
        guard let item = makeArgumentMenuItem(
            for: "bookmark.open",
            target: ActionTargetRef(kind: .bookmark, id: node.id),
            arguments: ["profile": .string(profile)],
            title: title
        ) else { return nil }
        item.image = node.icon ?? rowIcon("globe")
        item.toolTip = node.url.map { "\(node.title)\n\($0.absoluteString)" }
        return item
    }

    private func makeBookmarkFolderItem(
        title: String,
        folderID: String,
        icon: NSImage?,
        profile: String,
        emptyFolderTitle: String,
        openAllTitle: @escaping @MainActor (Int) -> String,
        bookmarkChildren: @escaping @MainActor (String) -> [BrowserMoreMenuBookmarkNode]
    ) -> NSMenuItem {
        let sub = NSMenu(title: title)
        sub.autoenablesItems = true
        let delegate = BookmarkActionFolderDelegate(
            folderID: folderID,
            profile: profile,
            emptyFolderTitle: emptyFolderTitle,
            openAllTitle: openAllTitle,
            bookmarkChildren: bookmarkChildren,
            registry: self
        )
        sub.delegate = delegate
        BookmarkActionFolderDelegate.retain(delegate, on: sub)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = icon
        item.submenu = sub
        return item
    }

    private static func truncatedMoreTitle(_ title: String) -> String {
        guard title.count > browserMoreMaxTitleLength else { return title }
        return String(title.prefix(browserMoreMaxTitleLength - 1)) + "…"
    }
}

/// Lazily fills a bookmark folder submenu on open using `ActionRegistry` items (`bookmark.open` / `bookmark.openAll`).
@MainActor
private final class BookmarkActionFolderDelegate: NSObject, NSMenuDelegate {
    private static var associationKey: UInt8 = 0

    static func retain(_ delegate: BookmarkActionFolderDelegate, on menu: NSMenu) {
        objc_setAssociatedObject(menu, &associationKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private let folderID: String
    private let profile: String
    private let emptyFolderTitle: String
    private let openAllTitle: @MainActor (Int) -> String
    private let bookmarkChildren: @MainActor (String) -> [BrowserMoreMenuBookmarkNode]
    private weak var registry: ActionRegistry?

    init(
        folderID: String,
        profile: String,
        emptyFolderTitle: String,
        openAllTitle: @escaping @MainActor (Int) -> String,
        bookmarkChildren: @escaping @MainActor (String) -> [BrowserMoreMenuBookmarkNode],
        registry: ActionRegistry
    ) {
        self.folderID = folderID
        self.profile = profile
        self.emptyFolderTitle = emptyFolderTitle
        self.openAllTitle = openAllTitle
        self.bookmarkChildren = bookmarkChildren
        self.registry = registry
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let registry else { return }
        let nodes = bookmarkChildren(folderID)
        for node in nodes {
            if let item = registry.makeBookmarkMenuItem(
                for: node, profile: profile, emptyFolderTitle: emptyFolderTitle,
                openAllTitle: openAllTitle, bookmarkChildren: bookmarkChildren
            ) {
                menu.addItem(item)
            }
        }
        let urlCount = nodes.count { !$0.isFolder }
        if nodes.isEmpty {
            let empty = NSMenuItem(title: emptyFolderTitle, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else if urlCount > 1,
                  let openAll = registry.makeArgumentMenuItem(
                      for: "bookmark.openAll",
                      target: ActionTargetRef(kind: .bookmark, id: folderID),
                      arguments: ["profile": .string(profile)],
                      title: openAllTitle(urlCount)
                  ) {
            menu.addItem(.separator())
            openAll.image = registry.rowIcon("square.on.square")
            menu.addItem(openAll)
        }
    }
}
