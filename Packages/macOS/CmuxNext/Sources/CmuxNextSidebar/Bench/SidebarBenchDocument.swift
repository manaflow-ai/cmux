#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalListCore
import CmuxNextDesign
import Foundation

/// A `ListFixture` as the sidebar's inputs, the way the app hands its rows to the model: one This Mac section of
/// groups (with their members) then loose rows, the pinned workspaces in the layout's Pinned section with their item
/// info (the band the list draws as blocks), and each row's `SidebarWorkspace`. The bench edits it (a pin, a new or
/// closed workspace, a dropped row, a status) and shows it again, as the app's document and row feed do.
struct SidebarBenchDocument {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
    /// `ListFixture.Group.tint` 0..<8 to the palette (grey is the no-color look, not a slot).
    static let tints: [GroupColor] = [.blue, .red, .yellow, .green, .pink, .purple, .cyan, .orange]

    private(set) var groups: [ListFixture.Group]
    /// Every workspace in list order (pins keep their place here: unpinned, a row goes back to its group).
    private(set) var workspaces: [ListFixture.Workspace]

    init(_ fixture: ListFixture) {
        groups = fixture.groups
        workspaces = fixture.workspaces
    }

    // MARK: The model's inputs

    var sections: [SidebarSection] {
        var members: [String: [SidebarWorkspace]] = [:]
        var loose: [SidebarNode] = []
        for workspace in workspaces where !workspace.pinned {
            if let group = workspace.groupID { members[group, default: []].append(Self.row(workspace)) } else { loose.append(.workspace(Self.row(workspace))) }
        }
        let groupNodes = groups.map { group in
            SidebarNode.group(SidebarGroup(id: GroupID(group.id), name: group.name, color: Self.tints[group.tint % Self.tints.count],
                                           isCollapsed: group.collapsed, workspaces: members[group.id] ?? []))
        }
        return [SidebarSection(kind: .machine(Self.machine), nodes: groupNodes + loose)]
    }

    var pinned: [ListFixture.Workspace] { workspaces.filter(\.pinned) }

    /// `base` with its Pinned section holding the pinned workspaces (none: no Pinned section).
    func layout(over base: SidebarLayoutDocument) -> SidebarLayoutDocument {
        var document = base
        document.sections.removeAll { $0.id == SidebarLayoutDocument.pinnedSectionID }
        let items = pinned.map { LayoutItem(id: Self.itemID($0.id), ref: .workspace($0.id)) }
        guard !items.isEmpty else { return document }
        let top = document.sections.firstIndex { $0.id == SidebarLayoutDocument.topSectionID }.map { $0 + 1 } ?? 0
        document.sections.insert(SidebarLayoutDocument.pinnedSection(items: items), at: min(top, document.sections.count))
        return document
    }

    /// `base` with each pinned workspace's tile info (the app's pinned workspace info: its title, status and unread).
    func itemInfo(over base: [LayoutItemID: SidebarItemInfo]) -> [LayoutItemID: SidebarItemInfo] {
        var infos = base.filter { !$0.key.rawValue.hasPrefix(Self.itemPrefix) }
        for workspace in pinned { infos[Self.itemID(workspace.id)] = Self.info(workspace) }
        return infos
    }

    static let itemPrefix = "itm-bench-pin-"
    static func itemID(_ workspace: String) -> LayoutItemID { LayoutItemID(itemPrefix + workspace) }

    static func info(_ workspace: ListFixture.Workspace) -> SidebarItemInfo {
        var info = SidebarItemInfo(title: workspace.title, symbol: "terminal", badge: workspace.unread > 0 ? workspace.unread : nil)
        info.workspace = WorkspaceID(workspace.id)
        info.workspaceRow = row(workspace)
        info.activity = activity(workspace.status)
        return info
    }

    static func row(_ workspace: ListFixture.Workspace) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID(workspace.id), machineID: .local, title: workspace.title, branch: workspace.detail,
                         agentWorking: workspace.status == .working,
                         unread: workspace.unread > 0 ? .count(workspace.unread) : .none,
                         activity: activity(workspace.status))
    }

    static func activity(_ status: ListFixture.Status) -> StatusIndicatorState {
        switch status {
        case .idle: .idle
        case .working: .working(progress: nil)
        case .needsYou: .waiting(kind: nil)
        case .failed: .error
        case .done: .success
        }
    }

    // MARK: Edits

    func workspace(_ id: String) -> ListFixture.Workspace? { workspaces.first { $0.id == id } }

    /// Applies one script change; answers the changed workspace.
    mutating func apply(_ change: ListUpdateScript.Change) -> ListFixture.Workspace? {
        func edit(_ id: String, _ body: (inout ListFixture.Workspace) -> Void) -> ListFixture.Workspace? {
            guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return nil }
            body(&workspaces[index])
            return workspaces[index]
        }
        switch change {
        case let .title(id, title): return edit(id) { $0.title = title }
        case let .detail(id, detail): return edit(id) { $0.detail = detail }
        case let .status(id, status): return edit(id) { $0.status = status }
        case let .unread(id, unread): return edit(id) { $0.unread = unread }
        }
    }

    mutating func setPinned(_ id: String, _ pinned: Bool) {
        guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return }
        workspaces[index].pinned = pinned
    }

    mutating func setCollapsed(_ group: String, _ collapsed: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == group }) else { return }
        groups[index].collapsed = collapsed
    }

    mutating func insert(_ workspace: ListFixture.Workspace, after anchor: String?) {
        let index = anchor.flatMap { id in workspaces.firstIndex { $0.id == id } }.map { $0 + 1 } ?? workspaces.count
        workspaces.insert(workspace, at: index)
    }

    mutating func remove(_ id: String) {
        workspaces.removeAll { $0.id == id }
    }

    /// Moves `id` into `group` (nil: loose), before `before` or after `after` (workspace ids), as a drop does.
    mutating func move(_ id: String, group: String?, before: String?, after: String?) {
        guard let from = workspaces.firstIndex(where: { $0.id == id }) else { return }
        var moved = workspaces.remove(at: from)
        moved.groupID = group
        moved.pinned = false
        let index = before.flatMap { anchor in workspaces.firstIndex { $0.id == anchor } }
            ?? after.flatMap { anchor in workspaces.firstIndex { $0.id == anchor }.map { $0 + 1 } }
            ?? workspaces.lastIndex { $0.groupID == group }.map { $0 + 1 }
            ?? workspaces.count
        workspaces.insert(moved, at: index)
    }
}
#endif
