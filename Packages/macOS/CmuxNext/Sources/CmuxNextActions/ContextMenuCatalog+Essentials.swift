/// The few rows a crowded right-click menu keeps at its top level (Leo 2026-10-11: the
/// workspace menu's twelve rows were "overwhelming"). Every other row of that menu moves into
/// one More submenu, in its old order (or, for a menu with a `Rows.more` list, More holds just
/// those rows and the palette keeps the rest, #66977); its short folders show there as sections, its long ones
/// as submenus (`inlineFolderLimit`). The close rows end the menu
/// after a separator. The group rows stay at the top level in their own section (Lawrence
/// 2026-10-14: "my groups UI is lost"); More never takes them.
nonisolated enum ContextMenuEssentials {
    struct Rows {
        /// The top-level rows, in order.
        let top: [ContextMenuEntry]
        /// The group rows: one top-level section after `top`, between separators.
        var group: [ContextMenuEntry] = []
        let close: [ActionID]
        /// The rows after the close rows, behind a separator (Chrome's Reopen Closed Tab).
        var tail: [ActionID] = []
        /// Top-level folders just above More: the menu's Copy ▸ (`copyFolder`).
        var beforeMore: [ContextMenuEntry] = []
        /// When set, More holds exactly these rows (those the menu places and does not show
        /// elsewhere), flat, and every other row of the menu is left out (the palette and the CLI
        /// keep them). The menu is then two levels at most: a top-level folder keeps
        /// only its plain rows (#66977). Nil moves every other row into More, as before.
        var more: [ContextMenuEntry]?
    }

    /// A choices row that always ends with this action, so its submenu shows with no choices
    /// too: Move to Group lists the groups, then New Group.
    static let choiceTrailers: [ActionID: ActionID] = ["moveWorkspaceToGroup": "workspace.moveToNewGroup", "tabGroup.addTab": "tabGroup.create"]

    /// Top-level rows of which a menu shows one for its target: the App hides the other
    /// (`ActionTargetVisibility.showOne`). Mark Workspace as Read shows on a row with an unread dot,
    /// Mark Workspace as Unread on any other row (#44931, as classic's Mark as Read / Mark as Unread).
    /// A menu's row cap counts each set once (``shownRowCount(_:)``).
    static let exclusiveRows: [Set<ActionID>] = [
        ["palette.markWorkspaceRead", "palette.markWorkspaceUnread"],
        ["sidebar.home.remove", "sidebar.home.add"],
    ]

    /// Context menu rows that show another action's shortcut: the key runs that action, which does the
    /// row's job on the selected workspace. Toggle Unread is classic's Option-Command-U (#44931).
    static let sharedShortcuts: [ActionID: ActionID] = ["palette.markWorkspaceRead": "toggleUnread", "palette.markWorkspaceUnread": "toggleUnread"]

    /// The workspace row's rows that `MenuIdentityHeader` folds into the one header at the top of the
    /// menu: Rename and the description rows become its Name and Description fields, the color rows
    /// its swatches (cmux-action-catalog `WORKSPACE_IDENTITY_HEADER`).
    static let identityHeaderRows: Set<ActionID> = [
        "renameWorkspace", "editWorkspaceDescription", "palette.clearWorkspaceDescription",
        "palette.workspaceColor", "palette.resetWorkspaceColor",
    ]

    /// How many top-level rows `ids` (a menu's top-level row ids) show at once: each `exclusiveRows` set,
    /// and the rows the identity header folds in (`identityHeaderRows`), count once.
    static func shownRowCount(_ ids: [String]) -> Int {
        let present = Set(ids.map(ActionID.init(rawValue:)))
        return ids.count - (exclusiveRows + [identityHeaderRows]).map { max($0.intersection(present).count - 1, 0) }.reduce(0, +)
    }

    static let menus: [ActionMenuContext: Rows] = [
        // One Chief action sits between the workspace folders and Restore Archived Workspaces.
        .sidebarBackground: Rows(top: [.folder(.group, []), .folder(.sort, [])],
                                 close: [],
                                 tail: ["workspace.restoreArchived"],
                                 beforeMore: [.action("sidebar.home.remove"), .action("sidebar.home.add")],
                                 more: []),
        // Menu Redesign: everyday workspace actions at the top, no Copy ▸ IDs, no Ask Chief / New
        // Workspace Below, and no More ▸ dumpster (`more: []`). `palette.resetWorkspaceColor` stays
        // in `top` so `MenuIdentityHeader.clearActions` still wires the No Color swatch and removes
        // the row before display; `workspace.duplicate` and `notifications.dismissHighlight` are
        // promoted cleanly to the top level, and Copy Link sits inline above Archive/Close.
        // Edit and Clear Workspace Description sit with Rename: `MenuIdentityHeader` takes them into
        // its Description field (`identityHeaderRows`), as classic's row menu offered them.
        .workspaceRow: Rows(top: [.action("renameWorkspace"), .action("editWorkspaceDescription"), .action("palette.clearWorkspaceDescription"),
                                  .choices("palette.workspaceColor"), .action("palette.resetWorkspaceColor"),
                                  .action("palette.toggleWorkspacePin"), .action("palette.markWorkspaceRead"),
                                  .action("palette.markWorkspaceUnread"), .action("workspace.duplicate"),
                                  .action("notifications.dismissHighlight")],
                            group: [.choices("moveWorkspaceToGroup"), .choices("workspace.moveToSpace"), .action("groupSelectedWorkspaces"),
                                    .action("removeWorkspaceFromGroup")],
                            close: ["workspace.toggleArchive", "closeWorkspace"],
                            beforeMore: [.action("palette.copyWorkspaceLink")], more: workspaceMore),
        // Menu Redesign: concise tab menu with no Copy ▸ IDs, no 12-direction Move ▸, and no More ▸
        // dumpster (`more: []`). Connected Devices… shows only while another device views the tab's
        // terminal; Add Tab to Group ends with New Tab Group via `choiceTrailers`; New Tab Group and
        // Remove from Group stay in the group section (check-group-menus.py).
        .tab: Rows(top: [.action("newTab.toRight"),
                         .separator,
                         .action("duplicateTab"), .action("reloadTab"), .action("renameTab"),
                         .action("palette.toggleTabPin"), .action("toggleTabAudioMute"), .action("terminal.connectedDevices")],
                   group: [.action("tabGroup.create"), .choices("tabGroup.addTab"), .action("tabGroup.removeTab"), .action("tab.moveToNewWindow")],
                   close: ["closeTab", "closeOtherTabsInPane", "closeTabsToRight"],
                   beforeMore: [.action("palette.copySurfaceLink")], more: []),
        // Menu Redesign: 7 everyday pane rows with no 40-row New ▸ matrix, no Split Left/Up, no
        // Swap/Move ▸, and no More ▸ dumpster (`more: []`). Copy Pane Link sits inline above Close Pane.
        .pane: Rows(top: [.action("splitRight"), .action("splitDown"), .separator,
                          .action("toggleSplitZoom"), .action("equalizeSplits"), .action("renamePane"), .separator],
                    close: ["closePane"], beforeMore: [.action("palette.copyPaneLink")], more: []),
    ]

    /// The workspace menu opened on one of several selected rows, as Chrome's menu on several
    /// selected tabs (Leo 2026-10-20): Group Selected Workspaces; Duplicate, Move ▸, Pin and Mute;
    /// Archive, Close, Close Other and Close Below; then Reopen Closed. Its rows act on every
    /// selected row (`WindowMembershipHandlers.rowTargets`) and say so (`NSMenu.namingWorkspaceSelection`).
    static let selectionMenus: [ActionMenuContext: Rows] = [
        // The color row and `palette.resetWorkspaceColor` become the header's swatches (No Color
        // included), coloring every selected row. No New Workspace Below and no More ▸ dumpster.
        .workspaceRow: Rows(top: [.choices("palette.workspaceColor"), .action("palette.resetWorkspaceColor"), .action("groupSelectedWorkspaces"), .separator,
                                  .action("workspace.duplicate"), .folder(.move, []), .action("palette.toggleWorkspacePin"),
                                  .action("workspace.toggleAudioMute"), .separator],
                            close: ["workspace.toggleArchive", "closeWorkspace", "palette.closeOtherWorkspaces", "palette.closeWorkspacesBelow"],
                            tail: ["reopenClosedWorkspace"], more: workspaceMore),
    ]

    /// Retained as empty after the Menu Redesign removed the workspace `More ▸` dumpster.
    static let workspaceMore: [ContextMenuEntry] = []

    /// `entries` (a whole generated menu) as its essential rows, its group section, More, and
    /// its close rows. A listed row the menu does not place is left out; a listed folder is
    /// the menu's generated folder of that kind (left out when the menu has none).
    static func apply(_ rows: Rows, to entries: [ContextMenuEntry]) -> [ContextMenuEntry] {
        var placed: Set<ActionID> = []
        ContextMenuCatalog.insertReferencedIDs(of: entries, into: &placed)
        let keep = { (entry: ContextMenuEntry) in ContextMenuCatalog.allReferencedIDsSatisfy(entry, placed.contains) }
        let flat = rows.more != nil
        let top = rows.top.compactMap { generated($0, in: entries, flat: flat) }.filter(keep), group = rows.group.filter(keep)
        let close = rows.close.filter(placed.contains), tail = rows.tail.filter(placed.contains)
        let beforeMore = rows.beforeMore.compactMap { generated($0, in: entries, flat: flat) }.filter(keep)
        // referencedIDs counts a choices row's trailer, so More drops New Group with Move to Group.
        // A section whose rows all went to the top leaves no empty section behind in More.
        var shown: Set<ActionID> = []
        ContextMenuCatalog.insertReferencedIDs(of: top, into: &shown)
        ContextMenuCatalog.insertReferencedIDs(of: group, into: &shown)
        ContextMenuCatalog.insertReferencedIDs(of: beforeMore, into: &shown)
        for id in close { shown.insert(id) }
        for id in tail { shown.insert(id) }
        let rest = if let list = rows.more {
            collapsingSeparators(ContextMenuCatalog.removing(shown, from: list.filter(keep)))
        } else {
            collapsingSeparators(inliningShortFolders(ContextMenuCatalog.removing(shown, from: entries)))
        }
        let more: [ContextMenuEntry] = rest.isEmpty ? [] : [.folder(.more, rest)]
        let groupSection: [ContextMenuEntry] = group.isEmpty ? [] : [.separator] + group + [.separator]
        // When Close is already among the frequent rows, separate More without adding an
        // empty trailing section. Menus with a closing section retain their existing order.
        let lower = beforeMore + more
        let moreSection: [ContextMenuEntry] = lower.isEmpty || !close.isEmpty || (top + groupSection).last == .separator ? lower : [.separator] + lower
        let closeSection: [ContextMenuEntry] = close.isEmpty ? [] : [.separator] + close.map(ContextMenuEntry.action)
        let tailSection: [ContextMenuEntry] = tail.isEmpty ? [] : [.separator] + tail.map(ContextMenuEntry.action)
        return collapsingSeparators(top + groupSection + moreSection + closeSection + tailSection)
    }

    /// The most rows a folder inside More may have and still show as a section of More, between
    /// separators, rather than a submenu of its own (Leo 2026-10-20: flatten "More ›"; a longer
    /// folder stays one submenu so More fits a laptop screen).
    static let inlineFolderLimit = 8

    /// More's top-level folders with at most `inlineFolderLimit` rows as sections, longer ones as
    /// they were. Copy ▸ stays one submenu wherever it is (a selection's More too), never loose rows.
    private static func inliningShortFolders(_ entries: [ContextMenuEntry]) -> [ContextMenuEntry] {
        var result: [ContextMenuEntry] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            guard case .folder(let folder, let children) = entry, folder != .copy,
                  ContextMenuCatalog.referencedIDCount(children) <= inlineFolderLimit else {
                result.append(entry)
                continue
            }
            result.append(.separator)
            result.append(contentsOf: children)
            result.append(.separator)
        }
        return result
    }

    /// A listed folder as the menu's own folder of that kind, with its rows (`flat`: only its plain
    /// rows and separators, so it opens no submenu of its own); other rows as listed.
    private static func generated(_ entry: ContextMenuEntry, in entries: [ContextMenuEntry], flat: Bool = false) -> ContextMenuEntry? {
        guard case .folder(let folder, _) = entry else { return entry }
        for case .folder(folder, let children) in entries {
            guard flat else { return .folder(folder, children) }
            let plain = collapsingSeparators(children.filter {
                switch $0 { case .action, .separator: true; default: false }
            })
            return plain.isEmpty ? nil : .folder(folder, plain)
        }
        return nil
    }

    /// `entries` with one separator between sections, none at the ends, inside folders too.
    private static func collapsingSeparators(_ entries: [ContextMenuEntry]) -> [ContextMenuEntry] {
        var result: [ContextMenuEntry] = []
        for entry in entries {
            switch entry {
            case .separator:
                if let last = result.last, last != ContextMenuEntry.separator { result.append(entry) }
            case .folder(let folder, let children):
                result.append(.folder(folder, collapsingSeparators(children)))
            default:
                result.append(entry)
            }
        }
        while case .separator? = result.last { result.removeLast() }
        return result
    }
}
