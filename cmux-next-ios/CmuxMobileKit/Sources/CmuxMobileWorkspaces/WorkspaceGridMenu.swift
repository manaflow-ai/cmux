#if os(iOS)
import CmuxMobileModel

/// The words and symbols of a workspace's own actions, one copy for every place that offers them:
/// its row's long-press menu in Workspaces (`WorkspacesList.rowMenu`) and the tab grid's More
/// (`WorkspaceGridMenu`).
enum WorkspaceActionCopy {
    static func pinTitle(pinned: Bool) -> String { pinned ? "Unpin Workspace" : "Pin Workspace" }
    static func pinSymbol(pinned: Bool) -> String { pinned ? "pin.slash" : "pin" }
    /// The Mac's row menu words (`archiving-DESIGN.md` "Surfaces").
    static func archiveTitle(archived: Bool) -> String { archived ? "Unarchive Workspace" : "Archive Workspace" }
    static func archiveSymbol(archived: Bool) -> String { archived ? "tray.and.arrow.up" : "archivebox" }
    static let moveToGroupTitle = "Move Workspace to Group…"
    static let moveToGroupSymbol = "folder.badge.questionmark"
    static let moveToNewGroupTitle = "Move Workspace to New Group"
    static let moveToNewGroupSymbol = "folder.badge.plus"
    static let removeFromGroupTitle = "Remove Workspace from Group"
    static let removeFromGroupSymbol = "folder.badge.minus"
    static let duplicateSymbol = "plus.square.on.square"
    /// Mark Workspace as Read / Unread: `unread` is what the row shows (`AppStore.showsUnread`).
    static func unreadTitle(unread: Bool) -> String { WorkspaceGridMenu.unreadSpoken(unread: unread) }
    static func unreadSymbol(unread: Bool) -> String { unread ? "envelope.open" : "envelope.badge" }
    /// The row's swipe button, short as Mail's.
    static func unreadSwipeTitle(unread: Bool) -> String {
        unread ? String(localized: "mobile.workspaceRow.swipe.read", defaultValue: "Read", bundle: .module)
            : String(localized: "mobile.workspaceRow.swipe.unread", defaultValue: "Unread", bundle: .module)
    }
    static let closeTitle = "Close Workspace"
    static let closeSymbol = "xmark"
    static let renameSymbol = "pencil"
    /// The question's title, and its button.
    static let renameQuestion = "Rename Workspace"
    static let renameConfirm = "Rename"
    static func closeQuestion(_ title: String) -> String { "Close \u{201C}\(title)\u{201D}?" }
    static func closeMessage(macName: String?) -> String { "Its tabs close on \(macName ?? "the Mac")." }
}

/// The tab grid's More (the top-right ellipsis): every action on the workspace as a whole, in
/// four sections (Aziz, 2026-12-17: "the top right ellipsis should have more things, all
/// intra-workspace level actions in particular"):
///
/// 1. Create: the grid's (+) options: one is a New Tab row; several, a New submenu (the (+)
///    menu's own name, and the Mac row's New folder).
/// 2. Organize: Select Tabs, as from a card's menu.
/// 3. The workspace, under its name: Rename…, Appearance (its color, Set Icon…), Pin, Mark as Read /
///    Unread, Move to Group…, Remove from Group, Duplicate, Copy Link. The Mac's workspace row
///    menu in its order, with Archive after Duplicate where its Mac keeps the sidebar document; each row offered only where the workspace's row in Workspaces offers
///    it: nothing for a Mac that is offline or a workspace still being made, pin, appearance, read
///    mark and group only on a Mac that arranges, Duplicate never for Home.
/// 4. Destructive: Close All Tabs, then Close Workspace, last.
///
/// New Tab, Select Tabs and Close All Tabs are the kit's own steps, asked through
/// `TabsKitOverviewRequest`; the rest are the workspace row's `WorkspaceCreator` calls. The
/// workspace's rows are short under its name ("Rename…", "Pin": the row's full words wrapped to
/// two lines in a menu this wide) and VoiceOver reads the full words (`Row.spoken`).
///
/// Left out, with why (verify/parity-mac/2026-12-17-workspace-grid-menu.md): Reopen Closed Tab, Close Other
/// Tabs, New Tab Group, sort and Open on Mac have no workspace-level verb on the Mac or the phone
/// (a tab's menu has its own); Files and Links and Connected Devices belong to a terminal tab.
struct WorkspaceGridMenu: Equatable {
    /// What a row does.
    enum Action: Hashable {
        /// The (+) option with this id.
        case newTab(String)
        case selectTabs
        case rename
        /// Nil: Reset Color.
        case setColor(WorkspaceColor?)
        case chooseIcon
        case setPinned(Bool)
        case setArchived(Bool)
        case setUnread(Bool)
        /// Into the group with this id (one of `Facts.groupChoices`).
        case moveToGroup(String)
        case moveToNewGroup
        case removeFromGroup
        case duplicate
        case copyLink
        case closeAllTabs
        case close
    }

    struct Row: Equatable, Identifiable {
        var id: String
        var title: String
        /// What VoiceOver reads when `title` leans on the section's header. Nil: the title. (The
        /// system's menu reads the row that opens the submenu by its title all the same.)
        var spoken: String?
        var systemImage: String
        /// A color's swatch in place of the symbol.
        var swatch: WorkspaceColor?
        var isDestructive = false
        /// Nil for a submenu (`children`).
        var action: Action?
        var children: [[Row]] = []
    }

    struct Section: Equatable {
        /// The header: the workspace's name over its rows. Nil: none.
        var title: String?
        var rows: [Row]
    }

    /// What the workspace allows now (`WorkspaceCreator`'s answers) and how it stands.
    struct Facts: Equatable {
        /// The workspace's name: the header of its rows.
        var title: String
        /// Rename and Close: its Mac is online and takes them, and it is not still being made.
        var canManage: Bool
        /// Pin, color, icon and the read mark.
        var canArrange: Bool
        var canGroup: Bool
        var canDuplicate: Bool
        var isPinned: Bool
        /// It is in a group now.
        var isGrouped: Bool
        /// The Mac's groups it can move into (not its own), in the Mac's order.
        var groupChoices: [Group]
        /// The grid's (+) options, in its order.
        var newTabOptions: [NewTab] = []
        var tabCount = 0
        /// Its palette color. Nil for none, or a color of the Mac's own (`#RRGGBB`): `hasColor`.
        var color: WorkspaceColor? = nil
        /// Any color (Reset Color).
        var hasColor = false
        /// The workspace shows unread on this phone (`AppStore.showsUnread`), as its row does.
        var hasUnread = false
        /// The Mac sent the workspace's link (Copy Link).
        var hasLink = false
        /// Archive / Unarchive: its Mac keeps the sidebar document.
        var canArchive = false
        var isArchived = false

        struct Group: Equatable {
            var id: String
            var name: String
        }

        struct NewTab: Equatable {
            var id: String
            var title: String
            var systemImage: String
        }
    }

    var sections: [Section]

    // The rows' words. The workspace's rows are short, under its name; each has its full words
    // for VoiceOver.
    static var newTabTitle: String { String(localized: "mobile.workspaceGridMenu.newTab", defaultValue: "New Tab", bundle: .module) }
    static var newTitle: String { String(localized: "mobile.workspaceGridMenu.new", defaultValue: "New", bundle: .module) }
    static var selectTabsTitle: String { String(localized: "mobile.workspaceGridMenu.selectTabs", defaultValue: "Select Tabs", bundle: .module) }
    static var renameTitle: String { String(localized: "mobile.workspaceGridMenu.rename", defaultValue: "Rename…", bundle: .module) }
    static var renameSpoken: String { String(localized: "mobile.workspaceGridMenu.rename.spoken", defaultValue: "Rename Workspace", bundle: .module) }
    static var appearanceTitle: String { String(localized: "mobile.workspaceGridMenu.appearance", defaultValue: "Appearance", bundle: .module) }
    static var resetColorTitle: String { String(localized: "mobile.workspaceGridMenu.resetColor", defaultValue: "Reset Color", bundle: .module) }
    static var iconTitle: String { String(localized: "mobile.workspaceGridMenu.icon", defaultValue: "Set Icon…", bundle: .module) }
    static func pinTitle(pinned: Bool) -> String {
        pinned ? String(localized: "mobile.workspaceGridMenu.unpin", defaultValue: "Unpin", bundle: .module)
            : String(localized: "mobile.workspaceGridMenu.pin", defaultValue: "Pin", bundle: .module)
    }
    static func pinSpoken(pinned: Bool) -> String {
        pinned ? String(localized: "mobile.workspaceGridMenu.unpin.spoken", defaultValue: "Unpin Workspace", bundle: .module)
            : String(localized: "mobile.workspaceGridMenu.pin.spoken", defaultValue: "Pin Workspace", bundle: .module)
    }
    static func unreadTitle(unread: Bool) -> String {
        unread ? String(localized: "mobile.workspaceGridMenu.markRead", defaultValue: "Mark as Read", bundle: .module)
            : String(localized: "mobile.workspaceGridMenu.markUnread", defaultValue: "Mark as Unread", bundle: .module)
    }
    static func unreadSpoken(unread: Bool) -> String {
        unread ? String(localized: "mobile.workspaceGridMenu.markRead.spoken", defaultValue: "Mark Workspace as Read", bundle: .module)
            : String(localized: "mobile.workspaceGridMenu.markUnread.spoken", defaultValue: "Mark Workspace as Unread", bundle: .module)
    }
    static var moveToGroupTitle: String { String(localized: "mobile.workspaceGridMenu.moveToGroup", defaultValue: "Move to Group…", bundle: .module) }
    static var moveToGroupSpoken: String {
        String(localized: "mobile.workspaceGridMenu.moveToGroup.spoken", defaultValue: "Move Workspace to Group", bundle: .module)
    }
    static var removeFromGroupTitle: String {
        String(localized: "mobile.workspaceGridMenu.removeFromGroup", defaultValue: "Remove from Group", bundle: .module)
    }
    static var removeFromGroupSpoken: String {
        String(localized: "mobile.workspaceGridMenu.removeFromGroup.spoken", defaultValue: "Remove Workspace from Group", bundle: .module)
    }
    static var duplicateTitle: String { String(localized: "mobile.workspaceGridMenu.duplicate", defaultValue: "Duplicate", bundle: .module) }
    static var duplicateSpoken: String {
        String(localized: "mobile.workspaceGridMenu.duplicate.spoken", defaultValue: "Duplicate Workspace", bundle: .module)
    }
    static var copyLinkTitle: String { String(localized: "mobile.workspaceGridMenu.copyLink", defaultValue: "Copy Link", bundle: .module) }
    static var copyLinkSpoken: String {
        String(localized: "mobile.workspaceGridMenu.copyLink.spoken", defaultValue: "Copy Workspace Link", bundle: .module)
    }
    static var closeAllTabsTitle: String { String(localized: "mobile.workspaceGridMenu.closeAllTabs", defaultValue: "Close All Tabs", bundle: .module) }
    static var closeWorkspaceTitle: String {
        String(localized: "mobile.workspaceGridMenu.closeWorkspace", defaultValue: "Close Workspace", bundle: .module)
    }
    static func archiveTitle(archived: Bool) -> String {
        archived ? String(localized: "mobile.workspaceGridMenu.unarchive", defaultValue: "Unarchive", bundle: .module)
            : String(localized: "mobile.workspaceGridMenu.archive", defaultValue: "Archive", bundle: .module)
    }
    static func archiveSpoken(archived: Bool) -> String {
        archived ? String(localized: "mobile.workspaceGridMenu.unarchive.spoken", defaultValue: "Unarchive Workspace", bundle: .module)
            : String(localized: "mobile.workspaceGridMenu.archive.spoken", defaultValue: "Archive Workspace", bundle: .module)
    }

    init(_ facts: Facts) {
        var sections: [Section] = []
        // Create: the grid's (+), here too.
        let options = facts.newTabOptions
        if options.count == 1, let only = options.first {
            sections.append(Section(rows: [Row(id: "workspace.newTab", title: Self.newTabTitle, systemImage: "plus", action: .newTab(only.id))]))
        } else if !options.isEmpty {
            let kinds = options.map { Row(id: "workspace.newTab.\($0.id)", title: $0.title, systemImage: $0.systemImage, action: .newTab($0.id)) }
            sections.append(Section(rows: [Row(id: "workspace.newTab", title: Self.newTitle, systemImage: "plus", children: [kinds])]))
        }
        // Organize: Select Tabs, while there is a tab to choose.
        if facts.tabCount > 0 {
            sections.append(Section(rows: [Row(id: "workspace.selectTabs", title: Self.selectTabsTitle, systemImage: "checkmark.circle", action: .selectTabs)]))
        }
        if facts.canManage {
            sections.append(Section(title: facts.title, rows: Self.workspaceRows(facts)))
        }
        // Destructive, last: Close All Tabs, then the one row that takes the screen away.
        var closes: [Row] = []
        if facts.tabCount > 0 {
            closes.append(Row(id: "workspace.closeAllTabs", title: Self.closeAllTabsTitle, systemImage: "xmark.square", isDestructive: true, action: .closeAllTabs))
        }
        if facts.canManage {
            closes.append(Row(id: "workspace.close", title: Self.closeWorkspaceTitle, systemImage: WorkspaceActionCopy.closeSymbol,
                              isDestructive: true, action: .close))
        }
        if !closes.isEmpty { sections.append(Section(rows: closes)) }
        self.sections = sections
    }

    /// Move to Group… (the Mac's other groups, then a new one by itself) and, for a workspace in
    /// a group, Remove from Group. One copy for the tab grid's More and the workspace's row menu in
    /// Workspaces (`WorkspacesList.rowMenu`), which run the chosen row through
    /// `WorkspaceCreator.runGroupRow`.
    static func groupRows(choices: [Facts.Group], isGrouped: Bool) -> [Row] {
        let groups = choices.map { Row(id: "workspace.group.\($0.id)", title: $0.name, systemImage: "folder", action: .moveToGroup($0.id)) }
        let new = Row(id: "workspace.group.new", title: WorkspaceActionCopy.moveToNewGroupTitle,
                      systemImage: WorkspaceActionCopy.moveToNewGroupSymbol, action: .moveToNewGroup)
        var rows = [Row(id: "workspace.group", title: moveToGroupTitle, spoken: moveToGroupSpoken,
                        systemImage: WorkspaceActionCopy.moveToGroupSymbol, children: [groups, [new]].filter { !$0.isEmpty })]
        if isGrouped {
            rows.append(Row(id: "workspace.group.remove", title: removeFromGroupTitle, spoken: removeFromGroupSpoken,
                            systemImage: WorkspaceActionCopy.removeFromGroupSymbol, action: .removeFromGroup))
        }
        return rows
    }

    /// The workspace's own rows, in the Mac's row menu order: Rename, its color (and the phone's
    /// icon), Pin, the read mark, Duplicate; its group; Copy Link.
    private static func workspaceRows(_ facts: Facts) -> [Row] {
        var rows = [Row(id: "workspace.rename", title: renameTitle, spoken: renameSpoken, systemImage: WorkspaceActionCopy.renameSymbol, action: .rename)]
        if facts.canArrange {
            // The Workspaces row's Appearance folder, one level deep: the palette (the current
            // color checked, the others their swatch), Reset Color, then Set Icon… (the picker has
            // Remove Icon).
            let colors = WorkspaceColor.allCases.map { color in
                facts.color == color
                    ? Row(id: "workspace.color.\(color.rawValue)", title: color.title, systemImage: "checkmark", action: .setColor(color))
                    : Row(id: "workspace.color.\(color.rawValue)", title: color.title, systemImage: "circle.fill", swatch: color, action: .setColor(color))
            }
            let reset = facts.hasColor ? [Row(id: "workspace.color.reset", title: resetColorTitle, systemImage: "circle.slash", action: .setColor(nil))] : []
            let icon = [Row(id: "workspace.icon", title: iconTitle, systemImage: "app.badge", action: .chooseIcon)]
            rows.append(Row(id: "workspace.appearance", title: appearanceTitle, systemImage: "paintbrush",
                            children: [colors, reset, icon].filter { !$0.isEmpty }))
            rows.append(Row(id: "workspace.pin", title: pinTitle(pinned: facts.isPinned), spoken: pinSpoken(pinned: facts.isPinned),
                            systemImage: WorkspaceActionCopy.pinSymbol(pinned: facts.isPinned), action: .setPinned(!facts.isPinned)))
            rows.append(Row(id: "workspace.unread", title: unreadTitle(unread: facts.hasUnread), spoken: unreadSpoken(unread: facts.hasUnread),
                            systemImage: WorkspaceActionCopy.unreadSymbol(unread: facts.hasUnread), action: .setUnread(!facts.hasUnread)))
        }
        if facts.canDuplicate {
            rows.append(Row(id: "workspace.duplicate", title: duplicateTitle, spoken: duplicateSpoken,
                            systemImage: WorkspaceActionCopy.duplicateSymbol, action: .duplicate))
        }
        if facts.canArchive {
            rows.append(Row(id: "workspace.archive", title: archiveTitle(archived: facts.isArchived),
                            spoken: archiveSpoken(archived: facts.isArchived),
                            systemImage: WorkspaceActionCopy.archiveSymbol(archived: facts.isArchived),
                            action: .setArchived(!facts.isArchived)))
        }
        if facts.canGroup {
            rows += groupRows(choices: facts.groupChoices, isGrouped: facts.isGrouped)
        }
        if facts.hasLink {
            rows.append(Row(id: "workspace.copyLink", title: copyLinkTitle, spoken: copyLinkSpoken, systemImage: "link", action: .copyLink))
        }
        return rows
    }
}

extension WorkspaceGridMenu.Facts.Group {
    /// One of the Mac's groups, as Move to Group… lists it.
    init(_ group: MacWorkspaceGroup) { self.init(id: group.id, name: group.displayName) }
}
#endif
