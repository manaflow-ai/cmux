public import CmuxNextSidebar

/// A drawn gap captured before an asynchronous create. Neighbors keep their
/// identity when a newer store snapshot inserts rows before the drop.
public struct WorkspaceGap: Hashable, Sendable {
    public let section: SectionID
    public let group: GroupID?
    private let before: SidebarNode.ID?
    private let after: SidebarNode.ID?

    public init?(_ position: DropPosition, in sections: [SidebarRowSection], moving: Set<String> = []) {
        guard let (_, members) = Self.members(section: position.section, group: position.group, in: sections, moving: moving) else { return nil }
        let index = min(max(position.index, 0), members.count)
        section = position.section
        group = position.group
        before = index < members.count ? members[index] : nil
        after = index > 0 ? members[index - 1] : nil
    }

    /// Where the gap is in `sections` now. A gap in a group is where those rows list the group: a group pinned on the
    /// sidebar document lists under its machine in the rows a create's stand-in draws over and in Pinned in the
    /// sidebar model, so the section the gap was captured in is not the one every caller's rows list it in.
    public func position(moving: Set<String>, in sections: [SidebarRowSection]) -> DropPosition? {
        guard let (section, members) = Self.members(section: section, group: group, in: sections, moving: moving) else { return nil }
        let index: Int
        if before == nil, after == nil { index = 0 } // captured in an empty container
        else if let before, let found = members.firstIndex(of: before) { index = found }
        else if let after, let found = members.firstIndex(of: after) { index = found + 1 }
        else { return nil } // Every neighbor it had is gone (the gap below a closed last row too): no slot, not index 0.
        return DropPosition(section: section, group: group, index: index)
    }

    /// The container's rows without `moving`, and the section that lists it: `section`, or for a group the section
    /// that lists the group in `sections` (`section` first, else Pinned or a custom section listing it for that
    /// machine, ``WorkspaceSlot/bands(for:in:)``; never another machine's list).
    private static func members(section: SectionID, group: GroupID?, in sections: [SidebarRowSection],
                                moving: Set<String>) -> (section: SectionID, ids: [SidebarNode.ID])? {
        let own = sections.first { $0.id == section }
        let home: SectionID, ids: [SidebarNode.ID]
        if let group {
            func listed(_ section: SidebarRowSection) -> (SectionID, SidebarGroup)? {
                for case let .group(value) in section.nodes where value.id == group { return (section.id, value) }
                return nil
            }
            guard let (at, found) = own.flatMap(listed) ?? WorkspaceSlot.bands(for: section, in: sections).lazy.compactMap(listed).first else { return nil }
            home = at
            ids = found.members.map { member in
                switch member {
                case let .workspace(workspace): .workspace(workspace.id)
                case let .item(item): .item(item.id)
                }
            }
        } else {
            guard let own else { return nil }
            home = own.id
            ids = own.nodes.map(\.id)
        }
        return (home, ids.filter { id in
            if case let .workspace(workspace) = id { return !moving.contains(workspace.rawValue) }
            return true
        })
    }
}
