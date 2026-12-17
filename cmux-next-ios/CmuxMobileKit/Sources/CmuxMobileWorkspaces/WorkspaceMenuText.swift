#if os(iOS)
import Foundation

/// The Workspaces list's long-press menu titles (the Mac's sidebar row and group menus). Each was a literal
/// handed to `UIAction(title:)` or `UIMenu(title:)`, a String shown as it is, so the whole menu read English on
/// every phone. They come from the Workspaces catalog, most in the Mac's own words (its ActionCatalog).
enum WorkspaceMenuText {
    static func showMac(_ name: String) -> String {
        String(localized: "mobile.workspaces.menu.showMac", defaultValue: "Show \(name)", bundle: .module)
    }
    static var unknownMac: String { String(localized: "mobile.workspaces.menu.unknownMac", defaultValue: "Unknown Mac", bundle: .module) }
    static var offline: String { String(localized: "mobile.workspaces.menu.offline", defaultValue: "Offline", bundle: .module) }
    static var copy: String { String(localized: "mobile.workspaces.menu.copy", defaultValue: "Copy", bundle: .module) }
    static var copyLink: String { String(localized: "mobile.workspaces.menu.copyLink", defaultValue: "Copy Workspace Link", bundle: .module) }
    static var copyID: String { String(localized: "mobile.workspaces.menu.copyID", defaultValue: "Copy Workspace ID", bundle: .module) }
    static var copyIDAndRef: String { String(localized: "mobile.workspaces.menu.copyIDAndRef", defaultValue: "Copy Workspace ID and Ref", bundle: .module) }
    static var rename: String { String(localized: "mobile.workspaces.menu.rename", defaultValue: "Rename", bundle: .module) }
    static var closeWorkspace: String { String(localized: "mobile.workspaces.menu.closeWorkspace", defaultValue: "Close Workspace", bundle: .module) }
    static var setColor: String { String(localized: "mobile.workspaces.menu.setColor", defaultValue: "Set Workspace Color…", bundle: .module) }
    static var resetColor: String { String(localized: "mobile.workspaces.menu.resetColor", defaultValue: "Reset Workspace Color", bundle: .module) }
    static var setIcon: String { String(localized: "mobile.workspaces.menu.setIcon", defaultValue: "Set Icon…", bundle: .module) }
    static var removeIcon: String { String(localized: "mobile.workspaces.menu.removeIcon", defaultValue: "Remove Icon", bundle: .module) }
    static var appearance: String { String(localized: "mobile.workspaces.menu.appearance", defaultValue: "Appearance", bundle: .module) }
    static var markRead: String { String(localized: "mobile.workspaces.menu.markRead", defaultValue: "Mark Workspace as Read", bundle: .module) }
    static var markUnread: String { String(localized: "mobile.workspaces.menu.markUnread", defaultValue: "Mark Workspace as Unread", bundle: .module) }
    static var clearName: String { String(localized: "mobile.workspaces.menu.clearName", defaultValue: "Clear Workspace Name", bundle: .module) }
    static var options: String { String(localized: "mobile.workspaces.menu.options", defaultValue: "Options", bundle: .module) }
    static var moveUp: String { String(localized: "mobile.workspaces.menu.moveUp", defaultValue: "Move Workspace Up", bundle: .module) }
    static var moveDown: String { String(localized: "mobile.workspaces.menu.moveDown", defaultValue: "Move Workspace Down", bundle: .module) }
    static var sort: String { String(localized: "mobile.workspaces.menu.sort", defaultValue: "Sort Workspaces", bundle: .module) }
    static var mergeInto: String { String(localized: "mobile.workspaces.menu.mergeInto", defaultValue: "Merge Workspace Into…", bundle: .module) }
    static var move: String { String(localized: "mobile.workspaces.menu.move", defaultValue: "Move", bundle: .module) }
    static var new: String { String(localized: "mobile.workspaces.menu.new", defaultValue: "New", bundle: .module) }
    static var moveToNewGroup: String { String(localized: "mobile.workspaces.menu.moveToNewGroup", defaultValue: "Move Workspace to New Group", bundle: .module) }
    static var moveToGroup: String { String(localized: "mobile.workspaces.menu.moveToGroup", defaultValue: "Move Workspace to Group…", bundle: .module) }
    static var removeFromGroup: String { String(localized: "mobile.workspaces.menu.removeFromGroup", defaultValue: "Remove Workspace from Group", bundle: .module) }
    static var group: String { String(localized: "mobile.workspaces.menu.group", defaultValue: "Group", bundle: .module) }
    static var close: String { String(localized: "mobile.workspaces.menu.close", defaultValue: "Close", bundle: .module) }
    static var deleteGroup: String { String(localized: "mobile.workspaces.menu.deleteGroup", defaultValue: "Delete Group", bundle: .module) }
    static var renameGroup: String { String(localized: "mobile.workspaces.menu.renameGroup", defaultValue: "Rename Group…", bundle: .module) }
    static var setGroupColor: String { String(localized: "mobile.workspaces.menu.setGroupColor", defaultValue: "Set Workspace Group Color…", bundle: .module) }
    static var duplicateGroup: String { String(localized: "mobile.workspaces.menu.duplicateGroup", defaultValue: "Duplicate Workspace Group", bundle: .module) }
    static var ungroup: String { String(localized: "mobile.workspaces.menu.ungroup", defaultValue: "Ungroup Workspaces", bundle: .module) }
    static var collapseOthers: String { String(localized: "mobile.workspaces.menu.collapseOthers", defaultValue: "Collapse Others", bundle: .module) }
    static var collapseAll: String { String(localized: "mobile.workspaces.menu.collapseAll", defaultValue: "Collapse All Groups", bundle: .module) }
    static var expandAll: String { String(localized: "mobile.workspaces.menu.expandAll", defaultValue: "Expand All Groups", bundle: .module) }
    static var removeAllColors: String { String(localized: "mobile.workspaces.menu.removeAllColors", defaultValue: "Remove All Workspace Colors", bundle: .module) }
    static var closeAllInGroup: String { String(localized: "mobile.workspaces.menu.closeAllInGroup", defaultValue: "Close All in Group", bundle: .module) }
    static var closeOtherGroups: String { String(localized: "mobile.workspaces.menu.closeOtherGroups", defaultValue: "Close Other Groups", bundle: .module) }
}
#endif
