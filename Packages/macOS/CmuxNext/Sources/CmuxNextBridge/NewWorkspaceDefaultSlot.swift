public import CmuxNextSettings
public import CmuxNextSidebar

/// `workspaces.newPlacement` for one new workspace whose entry point names
/// no place (Cmd-N, the palette, the sidebar's +, `cmux workspace new`, a
/// tab moved to a new workspace, a link or an agent opening one). Resolved once the daemon reports the
/// workspace, against the sidebar of the window that lists it, and written
/// by the row-drag path (`SidebarBridge.place`): personal order in the home
/// session, else the owning daemon's order. Either survives a relaunch and
/// shows in every window.
///
/// The rule: `top` is the first slot of the window's current workspace's
/// group when that one is in a group (Cmd-N in a group keeps the new one in
/// it, at the group's top, Lawrence 2026-10-28); else the first slot of the workspace's machine section, which
/// lists no pinned workspace (they show in the Pinned section above), above
/// every group, and right below the home workspace's row when the list shows
/// it. `afterCurrent` is right after the workspace the window showed
/// when the new one was asked for, inside its group when it has one; `top`
/// when that workspace is not in the section (pinned, Home, another machine,
/// none). `bottom` is the last slot of the current workspace's group; outside a
/// group it leaves the daemon's place, the end of the loose rows. So a new
/// workspace opened from inside a group stays in it under every value (cx-caoh),
/// a pinned group too: it lists in Pinned, and ``WorkspaceSlot`` finds it there.
public struct NewWorkspaceDefaultSlot: Hashable, Sendable {
    public var placement: NewWorkspacePlacement
    /// The workspace the window showed when the new one was asked for.
    public var current: String?
    /// The machine of `current`, when it was known at the press. A cold
    /// sidebar can briefly omit that row while its document projection catches
    /// up; only an omitted row on this same machine needs to defer placement.
    /// Nil when `current` shows in a band of the window's layout (pinned, the
    /// top region, a custom section): the list leaves that row out on purpose,
    /// so its absence is no stale layout and `afterCurrent` falls back to `top`
    /// (a member of a group listed there is found in that group instead).
    public var currentMachine: String?
    /// Its creator named `placement` (`agents chat new --top`): the daemon placed it by the setting, so `move` writes even its top slot.
    public var named = false

    /// The gaps right below and right above `current` in the window's rows at the press (``gaps(around:in:)``):
    /// where the new workspace goes when `current` closes before it is listed (by its next row, else its previous
    /// one), instead of the section's top.
    public var currentGaps: [WorkspaceGap]

    /// The archived groups, workspaces and items of the window's rows at the press, by id (``archived(around:in:)``);
    /// empty unless `current` sat in an archived group then. A create's stand-in row resolves its slot against rows
    /// that do not carry the sidebar document's marks yet (the sidebar's model sets them when it arranges its rows),
    /// so the marks read at the press stand in: the stand-in is drawn where the workspace lands, not in the group.
    public var archivedAtPress: Set<String> = []

    public init(placement: NewWorkspacePlacement, current: String? = nil, currentMachine: String? = nil, named: Bool = false,
                currentGaps: [WorkspaceGap] = []) {
        self.placement = placement
        self.current = current
        self.currentMachine = currentMachine
        self.named = named
        self.currentGaps = currentGaps
    }

    /// The rule for a press in a window whose sidebar shows `shown` (its rows as the sidebar's model lists them, with
    /// the sidebar document's marks): the gaps around `current` and the archived rows around it are read from them.
    public init(placement: NewWorkspacePlacement, current: String?, currentMachine: String?, shown: [SidebarRowSection]?) {
        self.init(placement: placement, current: current, currentMachine: currentMachine, currentGaps: Self.gaps(around: current, in: shown))
        archivedAtPress = Self.archived(around: current, in: shown)
    }

    /// The ids of the archived groups, workspaces and items in the section of `shown` that lists `current` inside an
    /// archived group; none when `current` sits in no archived group there.
    public static func archived(around current: String?, in shown: [SidebarRowSection]?) -> Set<String> {
        guard let current, let listed = shown?.first(where: { WorkspaceSlot.group(listing: current, in: [$0]) != nil }),
              NewWorkspaceDefaultSlot(placement: .top).outermostArchivedGroup(above: current, in: listed) != nil else { return [] }
        return Set(listed.nodes.compactMap { node -> String? in
            switch node {
            case let .workspace(workspace): workspace.isArchived ? workspace.id.rawValue : nil
            case let .item(item): item.isArchived ? item.id : nil
            case let .group(group): group.isArchived ? group.id.rawValue : nil
            }
        })
    }

    /// The gaps right below and right above workspace `current` in its container of the window's `shown` rows (its
    /// group, else the loose rows; pending rows left out), none when they do not list it.
    public static func gaps(around current: String?, in shown: [SidebarRowSection]?) -> [WorkspaceGap] {
        guard let current, let shown else { return [] }
        let sections = SidebarRowSection.withoutPlaceholders(shown)
        return [WorkspaceSlot.below(current), .above(current)].compactMap { slot in
            slot.position(moving: [], besides: current, in: sections).flatMap { WorkspaceGap($0, in: sections) }
        }
    }

    /// Right below `current`, else where it was when it closed during the create (`currentGaps`), else the end of
    /// the group it was in: what a new workspace made from the selected row resolves to (Leo 2026-11-06).
    private var belowCurrentOrItsPlace: [WorkspaceSlot] {
        (current.map { [WorkspaceSlot.below($0)] } ?? []) + currentGaps.map { .gap($0) }
            + (currentGaps.first?.group.map { [.endOfGroup($0)] } ?? [])
    }

    /// The current row is expected in this machine section but is not in the
    /// stale layout yet. Returning true keeps Cmd-N pending until the row is
    /// realized, instead of resolving the slot against an empty layout. Only
    /// while the window's rows are a projection behind the sidebar document
    /// (`catchingUp`, `layoutCatchingUp(_:rowsAt:)`): once they have caught up, a row still missing was
    /// left out on purpose (a filter, another space, a close) and the slot
    /// falls back as documented.
    public func awaitsCurrentAnchor(section: SectionID, in sections: [SidebarRowSection], home: String? = nil, catchingUp: Bool) -> Bool {
        guard catchingUp, placement == .afterCurrent, let current, let currentMachine,
              current != home,
              case let .machine(machine) = section, machine.rawValue == currentMachine,
              !sections.flatMap(\.workspaces).contains(where: { $0.id.rawValue == current }) else { return false }
        return true
    }

    /// Whether a window's rows built at `rowsAt` (the document's `shownChanges` then; nil: not built from its
    /// projection) are behind the app's sidebar document `store`: its drawn projection is behind its version, or the
    /// window's rows pass has not run since the projection changed (a cold or updated layout a hop before its rows show).
    public static func layoutCatchingUp(_ store: SidebarDocStore?, rowsAt: UInt64? = nil) -> Bool {
        guard let store, store.isActive else { return false }
        return store.shown == nil || store.shownVersion != store.version || rowsAt != store.shownChanges
    }

    /// The slot for new workspace `id` in `section` of a window's `sections`;
    /// nil keeps the daemon's place. `home` is the home workspace's id. `catchingUp`: the window's rows are a
    /// projection behind (`awaitsCurrentAnchor`).
    public func slot(for id: String, section: SectionID, in sections: [SidebarRowSection], home: String?, catchingUp: Bool = false) -> WorkspaceSlot? {
        if let beside = besideArchivedGroup(placing: id, section: section, in: sections, home: home) { return beside }
        switch placement {
        case .bottom:
            if let current, current != id, current != home,
               WorkspaceSlot.bottom(anchor: current).position(moving: [id], section: section, in: sections)?.group != nil {
                return .bottom(anchor: current)
            }
            return nil
        case .afterCurrent:
            if awaitsCurrentAnchor(section: section, in: sections, home: home, catchingUp: catchingUp) { return nil }
            if current != id, current != home,
               let slot = belowCurrentOrItsPlace.first(where: { $0.position(moving: [id], section: section, in: sections) != nil }) {
                return slot
            }
            return Self.top(for: id, section: section, in: sections, home: home)
        case .top:
            if let current, current != id, current != home,
               WorkspaceSlot.top(anchor: current).position(moving: [id], section: section, in: sections)?.group != nil {
                return .top(anchor: current)
            }
            return Self.top(for: id, section: section, in: sections, home: home)
        }
    }

    /// The slot of new workspace `id` when `current` sits in an archived group of `sections` (its own group, or one
    /// above it); nil when it sits in none. Making a workspace never puts it in an archived group, and the app's move
    /// must not either: the sidebar document brings back an archived group that a live row is moved into (user
    /// 2026-12-09, on a group that came back after a new workspace: "it incorrectly made the group itself unarchived").
    /// The setting applies beside the outermost archived group. Inside a group that is not archived: as from that
    /// group's own + (``slot(inGroup:members:)``). At a section's top level: first under `top`; the daemon's place
    /// (`.some(nil)`, the end of the loose rows) under `bottom`; under `afterCurrent` right above the list's archived
    /// rows, which list after every other row, so right above the group.
    private func besideArchivedGroup(placing id: String, section: SectionID, in sections: [SidebarRowSection], home: String?) -> WorkspaceSlot?? {
        guard let current, current != id,
              let listed = sections.first(where: { WorkspaceSlot.group(listing: current, in: [$0]) != nil }),
              let found = outermostArchivedGroup(above: current, in: listed) else { return nil }
        if let parent = found.parent {
            return .some(slot(inGroup: parent.id, members: parent.workspaces.map(\.id.rawValue).filter { $0 != id }))
        }
        let top = Self.top(for: id, section: section, in: sections, home: home)
        switch placement {
        case .top: return .some(top)
        case .bottom: return .some(nil)
        case .afterCurrent:
            // A group listed in Pinned or a custom section: loose there the workspace would be pinned, so its own list's top.
            guard listed.id == section, found.outer.parent == nil else { return .some(top) }
            let nodes = listed.nodes.filter { node in
                if case let .workspace(workspace) = node { return workspace.id.rawValue != id }
                return true
            }
            let firstArchived = nodes.firstIndex { node in
                switch node {
                case let .workspace(workspace): workspace.isArchived || archivedAtPress.contains(workspace.id.rawValue)
                case let .item(item): item.isArchived || archivedAtPress.contains(item.id)
                case let .group(group): group.parent == nil && isArchived(group)
                }
            }
            return .some(.at(DropPosition(section: section, index: firstArchived ?? nodes.count)))
        }
    }

    /// Archived by the rows' own mark, else by the marks read at the press (`archivedAtPress`).
    private func isArchived(_ group: SidebarGroup) -> Bool { group.isArchived || archivedAtPress.contains(group.id.rawValue) }

    /// The outermost archived group on the way up from the group of `listed` that holds `current`, with the group
    /// that holds it (nil at the section's top level); nil when none on the way is archived.
    private func outermostArchivedGroup(above current: String, in listed: SidebarRowSection) -> (outer: SidebarGroup, parent: SidebarGroup?)? {
        let groups = listed.nodes.compactMap { node -> SidebarGroup? in
            if case let .group(group) = node { return group }
            return nil
        }
        var outer: SidebarGroup?, next = WorkspaceSlot.group(listing: current, in: [listed])
        for _ in groups.indices {
            guard let group = next else { break }
            if isArchived(group) { outer = group }
            next = group.parent.flatMap { parent in groups.first { $0.id == parent } }
        }
        return outer.map { outer in (outer, outer.parent.flatMap { parent in groups.first { $0.id == parent } }) }
    }

    /// The move the app sends once the daemon reports new workspace `id`, or nil when the daemon's create already put it
    /// at ``slot(for:section:in:home:catchingUp:)``: the daemon places every new workspace by `workspaces.newPlacement` in
    /// the commit that creates it (first below Home under `top`, last under `bottom`), so a second write would be a second
    /// state change and render for the same order (plans/cmux-next/sidebar-ordering-DESIGN.md). Only a slot the daemon
    /// does not know is moved to: in the current workspace's group, every `afterCurrent` one, and every one made with no
    /// current workspace (the daemon anchors it to its active workspace, which a top page such as Home leaves on the
    /// parked one, #32731; under `top` that put it first in the parked workspace's group while its row drew loose at the
    /// top, then the row jumped into the group, Leo 2026-11-22, cmux#50539).
    public func move(for id: String, section: SectionID, in sections: [SidebarRowSection], home: String?, catchingUp: Bool = false) -> WorkspaceSlot? {
        guard let slot = slot(for: id, section: section, in: sections, home: home, catchingUp: catchingUp) else { return nil }
        if !named, placement != .afterCurrent, current != nil, slot == Self.top(for: id, section: section, in: sections, home: home) { return nil }
        return slot
    }

    /// The slot for a new workspace made inside group `group` from the group itself (its header's
    /// +, a double-click in its empty part), whose workspace rows are `members` in order: its
    /// first slot under `top`, right below the window's current workspace under `afterCurrent`
    /// when that one is a member (where it was, should it close during the create), else the group's
    /// end (Leo 2026-11-06), its last slot under `bottom`.
    public func slot(inGroup group: GroupID, members: [String]) -> WorkspaceSlot {
        let first = members.first.map { WorkspaceSlot.top(anchor: $0) } ?? .endOfGroup(group)
        switch placement {
        case .top: return first
        case .afterCurrent:
            if let current, members.contains(current) { return .first(belowCurrentOrItsPlace + [.endOfGroup(group)]) }
            return .endOfGroup(group)
        case .bottom: return .endOfGroup(group)
        }
    }

    /// First in the section, below a leading home row.
    private static func top(for id: String, section: SectionID, in sections: [SidebarRowSection], home: String?) -> WorkspaceSlot {
        let first = sections.first { $0.id == section }?.nodes.lazy.compactMap { node -> String? in
            guard case let .workspace(workspace) = node else { return "" }
            return workspace.id.rawValue == id ? nil : workspace.id.rawValue
        }.first
        if let home, first == home { return .below(home) }
        return .top(anchor: nil)
    }
}
