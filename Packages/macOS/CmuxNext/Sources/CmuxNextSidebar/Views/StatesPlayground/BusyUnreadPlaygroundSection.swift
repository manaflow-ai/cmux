import AppKit
import CmuxNextDesign

/// The Sidebar States Playground's "Working + Unread" sheet: compares all four `SidebarBusyUnreadMark`
/// treatments using the real `GroupHeaderRowView` and `WorkspaceRowView` at every density and text size,
/// in light and dark mode. Each variant shows:
/// 1. An open red group header whose working child is also unread (header rolls up the blue dot).
/// 2. A selected OSC 7501 (`activityFromProgram`) working + unread workspace row.
/// 3. An unselected working + unread workspace row.
/// 4. A working-only workspace row (reference plain spinner).
/// 5. An unread-only workspace row (reference plain blue dot).
/// 6. A collapsed group header whose children include both working and unread workspaces.
@MainActor
struct BusyUnreadPlaygroundSection {
    static let width: CGFloat = 240

    func section() -> SidebarStatesPlaygroundSection {
        SidebarStatesPlaygroundSection(title: "Working + Unread", looks: SidebarBusyUnreadMark.allCases.map(look))
    }

    private func look(_ variant: SidebarBusyUnreadMark) -> SidebarStatesPlaygroundLook {
        let title = variant == SidebarBusyUnreadMark.tunable.defaultValue
            ? "\(variant.tunableTitle) (default)"
            : variant.tunableTitle
        return SidebarStatesPlaygroundLook(title: title) { root in
            let rowHeight = SidebarDensityTokens.rowHeight
            let pitch = rowHeight + 2
            let rowCount = 6
            let total = pitch * CGFloat(rowCount)
            let width = Self.width
            let frame = NSRect(x: 0, y: root.bounds.height - total, width: width, height: total)

            func rowFrame(_ index: Int) -> NSRect {
                NSRect(x: 0, y: frame.maxY - pitch * CGFloat(index + 1) + 1, width: width, height: rowHeight)
            }

            var selectedBusyUnread = SidebarWorkspace(
                id: WorkspaceID("bu_sel_\(variant.rawValue)"), title: "shadow looks bad",
                agentWorking: true, kind: .terminal, unread: .dot, activity: .working)
            selectedBusyUnread.activityFromProgram = true

            let busyUnread = SidebarWorkspace(
                id: WorkspaceID("bu_row_\(variant.rawValue)"), title: "chat gui minimize iteration speed",
                agentWorking: true, kind: .terminal, unread: .dot, activity: .working)

            let workingOnly = SidebarWorkspace(
                id: WorkspaceID("bu_work_\(variant.rawValue)"), title: "Fix cookie loss after nightly update",
                agentWorking: true, kind: .terminal, unread: .none, activity: .working)

            let unreadOnly = SidebarWorkspace(
                id: WorkspaceID("bu_unread_\(variant.rawValue)"), title: "Release build pipeline",
                agentWorking: false, kind: .terminal, unread: .dot, activity: .idle)

            let openGroupID = GroupID("bu_open_\(variant.rawValue)")
            let openGroup = SidebarGroup(
                id: openGroupID, name: "12/7/26 sessions", color: .red, isCollapsed: false, isPinned: true,
                workspaces: [selectedBusyUnread, busyUnread, workingOnly])

            let collapsedGroupID = GroupID("bu_closed_\(variant.rawValue)")
            let collapsedGroup = SidebarGroup(
                id: collapsedGroupID, name: "Collapsed group", color: .purple, isCollapsed: true,
                workspaces: [busyUnread, workingOnly])

            // 0: Open group header (rolls up blue dot from its working+unread members)
            addGroupHeader(openGroup, collapsed: false, mark: variant, index: 0, frame: rowFrame(0), to: root)

            // 1..4: Workspace rows
            let options = SidebarLayoutOptions()
            addWorkspace(selectedBusyUnread, group: openGroupID, color: .red, depth: 1, selected: true,
                         mark: variant, index: 1, frame: rowFrame(1), options: options, to: root)
            addWorkspace(busyUnread, group: openGroupID, color: .red, depth: 1, selected: false,
                         mark: variant, index: 2, frame: rowFrame(2), options: options, to: root)
            addWorkspace(workingOnly, group: openGroupID, color: .red, depth: 1, selected: false,
                         mark: variant, index: 3, frame: rowFrame(3), options: options, to: root)
            addWorkspace(unreadOnly, group: nil, color: nil, depth: 0, selected: false,
                         mark: variant, index: 4, frame: rowFrame(4), options: options, to: root)

            // 5: Collapsed group header (working + unread combined mark on the header itself)
            addGroupHeader(collapsedGroup, collapsed: true, mark: variant, index: 5, frame: rowFrame(5), to: root)

            return frame
        }
    }

    private func addGroupHeader(_ group: SidebarGroup, collapsed: Bool, mark: SidebarBusyUnreadMark,
                                index: Int, frame: NSRect, to root: NSView) {
        let header = GroupHeaderRowView(key: .group(group.id))
        header.frame = frame
        root.addSubview(header)
        let row = SidebarRow(
            key: .group(group.id), y: 0, height: frame.height, section: .pinned, group: group.id,
            siblingIndex: index, parentIndex: nil, isLastInGroup: false, isCollapsed: collapsed,
            childCount: group.workspaces.count, groupColor: group.color)
        header.configure(group, row: row, details: GroupHeaderDetails(),
                         status: group.statusRollUp(collapsed: collapsed),
                         busyAndUnread: group.hasBusyAndUnread(collapsed: collapsed),
                         busyUnreadMark: mark, animated: false)
        header.layoutSubtreeIfNeeded()
        header.needsDisplay = true
    }

    private func addWorkspace(_ ws: SidebarWorkspace, group: GroupID?, color: GroupColor?, depth: Int,
                              selected: Bool, mark: SidebarBusyUnreadMark, index: Int, frame: NSRect,
                              options: SidebarLayoutOptions, to root: NSView) {
        let content = options.rowContent(ws, machine: nil)
        var row = SidebarRow(
            key: .workspace(ws.id), y: 0, height: frame.height, section: .pinned, group: group,
            siblingIndex: index, parentIndex: nil, isLastInGroup: false, isCollapsed: false,
            childCount: 0, groupColor: color, content: content)
        row.depth = depth
        let view = WorkspaceRowView(key: row.key)
        view.frame = frame
        root.addSubview(view)
        view.configure(ws, row: row, busyUnreadMark: mark)
        view.isSelected = selected
        view.layoutSubtreeIfNeeded()
        view.needsDisplay = true
    }
}
