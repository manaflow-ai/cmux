import AppKit
@testable import CmuxNextActions
import Testing

/// cmux#77117: Toggle Browser Focus Mode and Toggle Browser Design Mode sit directly at the top
/// level of the browser page context menu, and the empty Options ▸ submenu is removed.
@MainActor
struct BrowserPageContextMenuTests {
    /// The catalog descriptors with Toggle Browser Focus Mode and Toggle Browser Design Mode
    /// placed at the top level of `.browserPage` (matching the updated Rust catalog before and
    /// after the app FFI re-pin).
    private static func unfolderedBrowserPageDescriptors() -> [ActionDescriptor] {
        var descriptors = ActionCatalog.all
        let promoted: Set<ActionID> = ["toggleBrowserFocusMode", "toggleBrowserDesignMode"]
        for index in descriptors.indices where promoted.contains(descriptors[index].id) {
            for placementIndex in descriptors[index].surfacePlan.contextMenus.indices
                where descriptors[index].surfacePlan.contextMenus[placementIndex].context == .browserPage
            {
                descriptors[index].surfacePlan.contextMenus[placementIndex].folder = nil
            }
        }
        return descriptors
    }

    private static func hasOptionsFolder(_ entries: [ContextMenuEntry]) -> Bool {
        entries.contains { entry in
            switch entry {
            case .folder(.options, _): true
            case .folder(_, let children), .group(_, let children), .submenu(_, let children):
                hasOptionsFolder(children)
            default: false
            }
        }
    }

    private static func assertCleanSeparators(_ entries: [ContextMenuEntry]) {
        #expect(entries.first != .separator)
        #expect(entries.last != .separator)
        for (a, b) in zip(entries, entries.dropFirst()) {
            #expect(!(a == .separator && b == .separator))
        }
    }

    @Test func focusAndDesignModeAreTopLevelAndOptionsSubmenuIsRemoved() {
        let descriptors = Self.unfolderedBrowserPageDescriptors()
        let catalog = ContextMenuCatalog(descriptors: descriptors)

        for entries in [catalog.entries(for: .browserPage), catalog.browserPageAfterEngineMenu] {
            #expect(!Self.hasOptionsFolder(entries))
            #expect(entries.contains(.action("toggleBrowserFocusMode")))
            #expect(entries.contains(.action("toggleBrowserDesignMode")))
            Self.assertCleanSeparators(entries)
        }

        let registry = ActionRegistry(catalog: descriptors, aliases: ActionCatalog.legacyAliases)
        let menu = registry.makeContextMenu(
            for: .browserPage,
            target: ActionTargetRef(kind: .tab, id: "t1"),
            entries: catalog.browserPageAfterEngineMenu,
            implied: .browserFocused
        )
        let topLevelIDs = menu.items.compactMap { ActionRegistry.menuRun(of: $0)?.id }
        #expect(topLevelIDs.contains("toggleBrowserFocusMode"))
        #expect(topLevelIDs.contains("toggleBrowserDesignMode"))
        #expect(menu.items.first { $0.title == MenuFolder.options.title } == nil)
        #expect(menu.items.first?.isSeparatorItem != true)
        #expect(menu.items.last?.isSeparatorItem != true)
        for (a, b) in zip(menu.items, menu.items.dropFirst()) {
            #expect(!(a.isSeparatorItem && b.isSeparatorItem))
        }
    }

    @Test func savedLayoutWithRemovedOptionsSubmenuPromotesRowsCleanly() {
        let descriptors = Self.unfolderedBrowserPageDescriptors()
        let catalog = ContextMenuCatalog(descriptors: descriptors)
        let generated = catalog.entries(for: .browserPage)
        let legacyLayout = ContextMenuLayout(items: [
            .folder(
                key: ContextMenuLayout.folderKey(.options),
                title: nil,
                items: [.item("toggleBrowserFocusMode"), .item("toggleBrowserDesignMode")]
            ),
        ])

        let applied = legacyLayout.applied(to: generated)
        #expect(!Self.hasOptionsFolder(applied))
        #expect(applied.contains(.action("toggleBrowserFocusMode")))
        #expect(applied.contains(.action("toggleBrowserDesignMode")))
        Self.assertCleanSeparators(applied)
    }
}

/// Lucas 2026-12-08: the page menu ends on Developer Tools, below Share, after a separator. The host
/// adds Share after the catalog's rows, so the catalog's folders move after it.
@MainActor
struct ContextMenuFoldersLastTests {
    private static func row(_ title: String) -> NSMenuItem { NSMenuItem(title: title, action: nil, keyEquivalent: "") }

    @Test func foldersEndTheMenuAfterASeparator() throws {
        let folder = Self.row("Developer Tools")
        folder.identifier = NSUserInterfaceItemIdentifier(ContextMenuLayout.folderKey(try #require(MenuFolder.allCases.first)))
        let items = [Self.row("Hard Reload"), Self.row("Design Mode"), folder, .separator(), Self.row("Bookmark This Page"),
                     Self.row("Print…"), Self.row("Share")]
        let titles = ActionRegistry.foldersLast(items).map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(titles == ["Hard Reload", "Design Mode", "-", "Bookmark This Page", "Print…", "Share", "-", "Developer Tools"])
    }

    @Test func aMenuWithNoFolderStaysAsItIs() {
        let items = [Self.row("Share"), .separator(), Self.row("Print…")]
        #expect(ActionRegistry.foldersLast(items) == items)
    }
}
