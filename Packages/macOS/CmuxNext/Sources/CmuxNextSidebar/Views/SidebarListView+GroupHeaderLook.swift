import AppKit
import CmuxNextDesign

/// What `configure` hands a group's header: one source for the header's view and for the Metal list's check of whether
/// the header's drawing changed (`SidebarMetalList.inputs(of:in:)`).
struct SidebarGroupHeaderLook {
    var group: SidebarGroup
    var details: GroupHeaderDetails
    var status: StatusIndicatorState
    var busyAndUnread: Bool

    /// What the header shows of it (`GroupHeaderRowView.Content`).
    func content(row: SidebarRow) -> GroupHeaderRowView.Content {
        GroupHeaderRowView.Content(group, row: row, details: details, rollUp: status, busyAndUnread: busyAndUnread)
    }
}

extension SidebarListView {
    func groupHeaderLook(_ id: GroupID, row: SidebarRow) -> SidebarGroupHeaderLook? {
        // The model's own group when the cache (rebuilt on reload) lags it: a held drag shows the live sections.
        guard var group = groups[id] ?? model.group(id) else { return nil }
        // `sidebar.showColors` off: the header draws as a group with no color; its stored color stays.
        if !model.showsColors { group.tint = .none } else if let drawn = drawnTints[id] { group.tint = drawn }
        var details = model.groupHeaderDetails
        details.otherStates = model.detailedStatus
        // A collapsed group holding subgroups shows their unread and loading too (nested-groups prototype):
        // its header is the only row left of the whole subtree.
        let nestedIDs = (groupSubtrees[id]?.count ?? 0) > 1 ? groupSubtrees[id] : nil
        if row.isCollapsed, let nestedIDs {
            let nested = nestedIDs.filter { $0 != id }.compactMap { groups[$0] }
            if !nested.isEmpty { group.workspaces += nested.flatMap(\.workspaces); details.unreadCount = true }
        }
        // Lawrence msg 11983: open or collapsed, the header rolls up its whole subtree's most urgent state.
        var subtree = group
        if !row.isCollapsed, let nestedIDs {
            subtree.workspaces += nestedIDs.filter { $0 != id }.compactMap { groups[$0] }.flatMap(\.workspaces)
        }
        return SidebarGroupHeaderLook(group: group, details: details, status: subtree.statusRollUp(collapsed: row.isCollapsed),
                                      busyAndUnread: subtree.hasBusyAndUnread(collapsed: row.isCollapsed))
    }
}
