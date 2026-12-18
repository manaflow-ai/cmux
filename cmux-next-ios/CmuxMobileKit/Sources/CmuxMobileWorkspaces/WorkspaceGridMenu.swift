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
    static let closeTitle = "Close Workspace"
    static let closeSymbol = "xmark"
    static let renameSymbol = "pencil"
    /// The question's title, and its button.
    static let renameQuestion = "Rename Workspace"
    static let renameConfirm = "Rename"
    static func closeQuestion(_ title: String) -> String { "Close \u{201C}\(title)\u{201D}?" }
    static func closeMessage(macName: String?) -> String { "Its tabs close on \(macName ?? "the Mac")." }
}

/// The workspace's own actions in the tab grid's More menu, under the kit's rows about every tab
/// (Close All Tabs): Rename, Pin, its group and Duplicate under the workspace's name, then Close
/// Workspace by itself, last (Aziz, 2026-12-15: "the top-right ellipsis menu should have
/// workspace-level actions (rename, pin, move to group, close workspace, etc.) in addition to the
/// all-tabs options").
///
/// The same actions as the workspace's row in Workspaces, each offered only where the row offers
/// it: nothing for a Mac that is offline or a workspace still being made, pin and group only on a
/// Mac that arranges, Duplicate never for Home. The section's header is the workspace's name, so
/// its rows are short ("Rename…", "Pin", "Move to Group…", "Duplicate": the row's full words
/// wrapped to two lines in a menu this wide) and VoiceOver reads the full words (`Row.spoken`).
/// Close Workspace stands outside the header, beside Close All Tabs, and says which it closes.
struct WorkspaceGridMenu: Equatable {
    /// What a row does.
    enum Action: Hashable {
        case rename
        case setPinned(Bool)
        case setArchived(Bool)
        /// Into the group with this id (one of `Facts.groupChoices`).
        case moveToGroup(String)
        case moveToNewGroup
        case removeFromGroup
        case duplicate
        case close
    }

    struct Row: Equatable, Identifiable {
        var id: String
        var title: String
        /// What VoiceOver reads when `title` leans on the section's header. Nil: the title. (The
        /// system's menu reads the row that opens the submenu by its title all the same.)
        var spoken: String?
        var systemImage: String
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
        /// Pin (and the order, color and read mark the row's menu has).
        var canArrange: Bool
        var canGroup: Bool
        var canDuplicate: Bool
        var isPinned: Bool
        /// It is in a group now.
        var isGrouped: Bool
        /// The Mac's groups it can move into (not its own), in the Mac's order.
        var groupChoices: [Group]
        /// Archive / Unarchive: its Mac keeps the sidebar document.
        var canArchive = false
        var isArchived = false

        struct Group: Equatable {
            var id: String
            var name: String
        }
    }

    var sections: [Section]

    // The rows' short words, under the workspace's name.
    static let renameTitle = "Rename…"
    static let renameSpoken = "Rename Workspace"
    static func pinTitle(pinned: Bool) -> String { pinned ? "Unpin" : "Pin" }
    static func archiveTitle(archived: Bool) -> String { archived ? "Unarchive" : "Archive" }
    static let moveToGroupTitle = "Move to Group…"
    static let moveToGroupSpoken = "Move Workspace to Group"
    static let removeFromGroupTitle = "Remove from Group"
    static let duplicateTitle = "Duplicate"

    /// On the main actor: Duplicate's spoken words are `WorkspaceCreator`'s (the Mac's own).
    @MainActor init(_ facts: Facts) {
        guard facts.canManage else {
            sections = []
            return
        }
        var manage = [Row(id: "workspace.rename", title: Self.renameTitle, spoken: Self.renameSpoken,
                          systemImage: WorkspaceActionCopy.renameSymbol, action: .rename)]
        if facts.canArrange {
            manage.append(Row(id: "workspace.pin", title: Self.pinTitle(pinned: facts.isPinned),
                              spoken: WorkspaceActionCopy.pinTitle(pinned: facts.isPinned),
                              systemImage: WorkspaceActionCopy.pinSymbol(pinned: facts.isPinned), action: .setPinned(!facts.isPinned)))
        }
        if facts.canArchive {
            manage.append(Row(id: "workspace.archive", title: Self.archiveTitle(archived: facts.isArchived),
                              spoken: WorkspaceActionCopy.archiveTitle(archived: facts.isArchived),
                              systemImage: WorkspaceActionCopy.archiveSymbol(archived: facts.isArchived),
                              action: .setArchived(!facts.isArchived)))
        }
        if facts.canGroup {
            // The row's Group folder, opened one level up: its groups, then a new one by itself.
            let groups = facts.groupChoices.map { Row(id: "workspace.group.\($0.id)", title: $0.name, systemImage: "folder", action: .moveToGroup($0.id)) }
            let new = Row(id: "workspace.group.new", title: WorkspaceActionCopy.moveToNewGroupTitle,
                          systemImage: WorkspaceActionCopy.moveToNewGroupSymbol, action: .moveToNewGroup)
            manage.append(Row(id: "workspace.group", title: Self.moveToGroupTitle, spoken: Self.moveToGroupSpoken,
                              systemImage: WorkspaceActionCopy.moveToGroupSymbol, children: [groups, [new]].filter { !$0.isEmpty }))
            if facts.isGrouped {
                manage.append(Row(id: "workspace.group.remove", title: Self.removeFromGroupTitle, spoken: WorkspaceActionCopy.removeFromGroupTitle,
                                  systemImage: WorkspaceActionCopy.removeFromGroupSymbol, action: .removeFromGroup))
            }
        }
        if facts.canDuplicate {
            manage.append(Row(id: "workspace.duplicate", title: Self.duplicateTitle, spoken: WorkspaceCreator.duplicateTitle,
                              systemImage: WorkspaceActionCopy.duplicateSymbol, action: .duplicate))
        }
        // By itself and last: the one row here that takes the screen away.
        let close = Row(id: "workspace.close", title: WorkspaceActionCopy.closeTitle, systemImage: WorkspaceActionCopy.closeSymbol,
                        isDestructive: true, action: .close)
        sections = [Section(title: facts.title, rows: manage), Section(title: nil, rows: [close])]
    }
}
#endif
