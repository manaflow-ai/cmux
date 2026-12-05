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

    /// One Copy ▸ on the workspace, tab and pane menus, at their top level just above More, the
    /// right-clicked object's link first, then its ID and the other identifiers (Leo 2026-10-29: "I
    /// feel like there's a much better way of doing things than just all of these menus ... there's no
    /// link to workspace, which is, I mean, that seems pretty important"). It was a section of More's
    /// seven loose Copy rows on a tab and none on a workspace.
    static let copyFolder: [ContextMenuEntry] = [.folder(.copy, [])]

    /// A choices row that always ends with this action, so its submenu shows with no choices
    /// too: Move to Group lists the groups, then New Group.
    static let choiceTrailers: [ActionID: ActionID] = ["moveWorkspaceToGroup": "workspace.moveToNewGroup", "tabGroup.addTab": "tabGroup.create"]

    /// Top-level rows of which a menu shows one for its target: the App hides the other
    /// (`ActionTargetVisibility.showOne`). Mark Workspace as Read shows on a row with an unread dot,
    /// Mark Workspace as Unread on any other row (#44931, as classic's Mark as Read / Mark as Unread).
    /// A menu's row cap counts each set once (``shownRowCount(_:)``).
    static let exclusiveRows: [Set<ActionID>] = [["palette.markWorkspaceRead", "palette.markWorkspaceUnread"]]

    /// Context menu rows that show another action's shortcut: the key runs that action, which does the
    /// row's job on the selected workspace. Toggle Unread is classic's Option-Command-U (#44931).
    static let sharedShortcuts: [ActionID: ActionID] = ["palette.markWorkspaceRead": "toggleUnread", "palette.markWorkspaceUnread": "toggleUnread"]

    /// How many top-level rows `ids` (a menu's top-level row ids) show at once: each `exclusiveRows` set counts once.
    static func shownRowCount(_ ids: [String]) -> Int {
        let present = Set(ids.map(ActionID.init(rawValue:)))
        return ids.count - exclusiveRows.map { max($0.intersection(present).count - 1, 0) }.reduce(0, +)
    }

    static let menus: [ActionMenuContext: Rows] = [
        // #66977 ("pls fix ux", "too much stuff here": ~50 rows, More ▸ Options ▸ Notification Sound ▸):
        // the everyday rows at the top, as Chrome's, Arc's and Linear's row menus: the name field and
        // swatches (Rename and the color row, MenuIdentityHeader), Pin, Mark as Read / Unread (#44931;
        // the App shows the one that fits the row, `exclusiveRows`), New Workspace Below, Ask Chief
        // About This… (u5402), the group rows (Lawrence 2026-10-14: "my groups UI is lost"), Copy ▸,
        // one flat More (`workspaceMore`), then Archive and Close (#48536). Move ▸ (window and Space
        // moves) read as a second Move beside Move to Group: Move to Space ▸ (shown only with a
        // second Space) joins Move to Group, Move to New Window sits in More, and Duplicate to Space,
        // Move to Window… and Merge Into… are in the palette.
        .workspaceRow: Rows(top: [.action("renameWorkspace"), .action("palette.toggleWorkspacePin"),
                                  .action("palette.markWorkspaceRead"), .action("palette.markWorkspaceUnread"), .choices("palette.workspaceColor"),
                                  .action("workspace.newBelow"), .action("home.messageAbout")],
                            group: [.choices("moveWorkspaceToGroup"), .choices("workspace.moveToSpace"), .action("groupSelectedWorkspaces"),
                                    .action("removeWorkspaceFromGroup")],
                            close: ["workspace.toggleArchive", "closeWorkspace"], beforeMore: copyFolder, more: workspaceMore),
        // New Tab to the Right and the group rows stay at the top (Lawrence 2026-10-14, "my groups
        // UI is lost"; scripts/cmux-next/check-group-menus.py), then the frequent tab actions (Leo
        // 2026-10-23: keep the obviously useful rows) led by Rename Tab (#75253: "im not able to
        // rename my tabs here"; #22215 had moved it into More), then Copy ▸ and More. Moves and
        // Restart remain in More; specialist commands stay in the palette. Target-aware filtering
        // still hides page-only rows for terminal tabs.
        .tab: Rows(top: [.action("newTab.toRight"), .action("tabGroup.create"), .choices("tabGroup.addTab"), .action("tabGroup.removeTab"),
                         .separator,
                         .action("renameTab"), .action("reloadTab"), .action("duplicateTab"),
                         .action("palette.toggleTabPin"), .action("toggleTabAudioMute"),
                         .action("closeTab"), .action("closeOtherTabsInPane"), .action("closeTabsToRight")],
                   close: [], beforeMore: copyFolder),
        // Split Left and Split Up sit in Split beside Split Right and Split Down (menu audit S1).
        .pane: Rows(top: [.action("splitRight"), .action("splitDown"), .folder(.split, []), .action("toggleSplitZoom"), .action("renamePane")],
                    close: ["closePane"], beforeMore: copyFolder),
    ]

    /// The workspace menu opened on one of several selected rows, as Chrome's menu on several
    /// selected tabs (Leo 2026-10-20): New Workspace Below and Group Selected Workspaces (the Cmd-Shift-G action); Duplicate, Move ▸,
    /// Pin and Mute; More; then Close Workspaces, Close Other Workspaces and Close Workspaces Below,
    /// which keep the selection (`WorkspaceClose.keeping`); then Reopen Closed Workspace. Its
    /// rows act on every selected row (`WindowMembershipHandlers.rowTargets`) and say so
    /// (`NSMenu.namingWorkspaceSelection`).
    static let selectionMenus: [ActionMenuContext: Rows] = [
        // The color row becomes the header's swatches, which color every selected row (MenuIdentityHeader).
        .workspaceRow: Rows(top: [.choices("palette.workspaceColor"), .action("workspace.newBelow"), .action("groupSelectedWorkspaces"), .separator,
                                  .action("workspace.duplicate"), .folder(.move, []), .action("palette.toggleWorkspacePin"),
                                  .action("workspace.toggleAudioMute"), .separator],
                            // Archive opens the closing section here too, as on one row (#48595): every selected
                            // row takes the right-clicked row's new state (`workspace.toggleArchive`). Leo, 2026-11-21:
                            // "there's no right click archive chat in the left bit."
                            close: ["workspace.toggleArchive", "closeWorkspace", "palette.closeOtherWorkspaces", "palette.closeWorkspacesBelow"],
                            tail: ["reopenClosedWorkspace"], more: workspaceMore),
    ]

    /// The workspace menus' More (#66977): one flat list of the less frequent rows a person still
    /// reaches for on one workspace, then the few bulk rows Chrome's tab menu has (Close Others,
    /// Close Below, Reopen Closed) and Archive Others. Everything else the menu used to carry
    /// (Notification Sound ▸, the name, description and browser-profile Clear rows, Follow and
    /// Unfollow, the Above and In Group bulk variants, Close All, Save and Close, Point at Element…,
    /// Reveal in Sidebar, the New ▸ and Open In variants, Disconnect) is in the command palette only.
    /// Customize… stays last, as on each big part's menu (#43407). A row hidden for the
    /// target (Reconnect on a local workspace) does not show; separators collapse.
    static let workspaceMore: [ContextMenuEntry] = [
        // The header's No Color swatch (MenuIdentityHeader.clearActions takes this row out of More).
        .action("palette.resetWorkspaceColor"),
        .action("workspace.duplicate"), .action("moveWorkspaceToNewWindow"), .separator,
        .action("workspace.setIcon"), .action("editWorkspaceDescription"), .action("palette.workspaceStatus"),
        .action("markWorkspaceDone"), .separator,
        // Dismiss Highlight shows only while the row rings (SidebarContextMenus, cx-epgo); #67066 had left it out.
        .action("notifications.dismissHighlight"),
        .action("notifications.toggleWorkspaceMute"), .action("workspace.toggleKeepAwake"), .action("workspace.hibernate"), .separator,
        .action("reconnectWorkspace"), .separator,
        .action("palette.closeOtherWorkspaces"), .action("palette.closeWorkspacesBelow"),
        .action("workspace.archiveOtherWorkspaces"), .action("reopenClosedWorkspace"), .separator,
        .action("customize.open"),
    ]

    /// `entries` (a whole generated menu) as its essential rows, its group section, More, and
    /// its close rows. A listed row the menu does not place is left out; a listed folder is
    /// the menu's generated folder of that kind (left out when the menu has none).
    static func apply(_ rows: Rows, to entries: [ContextMenuEntry]) -> [ContextMenuEntry] {
        let placed = Set(ContextMenuCatalog.referencedIDs(entries))
        let keep = { (entry: ContextMenuEntry) in ContextMenuCatalog.referencedIDs([entry]).allSatisfy(placed.contains) }
        let flat = rows.more != nil
        let top = rows.top.compactMap { generated($0, in: entries, flat: flat) }.filter(keep), group = rows.group.filter(keep)
        let close = rows.close.filter(placed.contains), tail = rows.tail.filter(placed.contains)
        let beforeMore = rows.beforeMore.compactMap { generated($0, in: entries, flat: flat) }.filter(keep)
        // referencedIDs counts a choices row's trailer, so More drops New Group with Move to Group.
        // A section whose rows all went to the top leaves no empty section behind in More.
        let shown = Set(ContextMenuCatalog.referencedIDs(top + group + beforeMore) + close + tail)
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
        return top + groupSection + moreSection + closeSection + tailSection
    }

    /// The most rows a folder inside More may have and still show as a section of More, between
    /// separators, rather than a submenu of its own (Leo 2026-10-20: flatten "More ›"; a longer
    /// folder stays one submenu so More fits a laptop screen).
    static let inlineFolderLimit = 8

    /// More's top-level folders with at most `inlineFolderLimit` rows as sections, longer ones as
    /// they were. Copy ▸ stays one submenu wherever it is (a selection's More too), never loose rows.
    private static func inliningShortFolders(_ entries: [ContextMenuEntry]) -> [ContextMenuEntry] {
        entries.flatMap { entry -> [ContextMenuEntry] in
            guard case .folder(let folder, let children) = entry, folder != .copy,
                  ContextMenuCatalog.referencedIDs(children).count <= inlineFolderLimit else { return [entry] }
            return [.separator] + children + [.separator]
        }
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
