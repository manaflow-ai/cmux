public import CmuxNextSidebar

/// A drawn gap captured before an asynchronous create. Neighbors keep their
/// identity when a newer store snapshot inserts rows before the drop.
public struct WorkspaceGap: Hashable, Sendable {
    public let section: SectionID
    public let group: GroupID?
    private let before: SidebarNode.ID?
    private let after: SidebarNode.ID?

    /// The gap at `position` (counted without `moving`'s rows): the rows on either side of it, read in place up to it.
    public init?(_ position: DropPosition, in sections: [SidebarRowSection], moving: Set<String> = []) {
        guard let members = Self.members(section: position.section, group: position.group, in: sections, moving: moving) else { return nil }
        let index = max(position.index, 0)
        var (last, next): (SidebarNode.ID?, SidebarNode.ID?) = (nil, nil)
        for (offset, id) in members.enumerated() {
            if offset == index {
                next = id
                break
            }
            last = id
        }
        section = position.section
        group = position.group
        before = next
        after = index > 0 ? last : nil // past the end: after the last row, as the position clamps there
    }

    /// The gaps right below and right above the row at `index` of `ids` (its container's rows in order; nil for a row
    /// a gap leaves out): each names the nearest kept row on either side, read in place, none past them.
    static func around<Rows: BidirectionalCollection<SidebarNode.ID?>>(_ index: Rows.Index, of ids: Rows, section: SectionID,
                                                                         group: GroupID?) -> [WorkspaceGap] where Rows.Index == Int {
        let anchor = ids[index]
        let next = ids[(index + 1)...].lazy.compactMap { $0 }.first
        let previous = ids[..<index].reversed().lazy.compactMap { $0 }.first
        return [WorkspaceGap(section: section, group: group, before: next, after: anchor),
                WorkspaceGap(section: section, group: group, before: anchor, after: previous)]
    }

    private init(section: SectionID, group: GroupID?, before: SidebarNode.ID?, after: SidebarNode.ID?) {
        (self.section, self.group, self.before, self.after) = (section, group, before, after)
    }

    public func position(moving: Set<String>, in sections: [SidebarRowSection]) -> DropPosition? {
        guard let members = Self.members(section: section, group: group, in: sections, moving: moving) else { return nil }
        let index: Int
        if before == nil, after == nil { index = 0 } // captured in an empty container
        else if let before, let found = members.enumerated().first(where: { $0.element == before })?.offset { index = found }
        else if let after, let found = members.enumerated().first(where: { $0.element == after })?.offset { index = found + 1 }
        else { return nil } // Every neighbor it had is gone (the gap below a closed last row too): no slot, not index 0.
        return DropPosition(section: section, group: group, index: index)
    }

    /// The rows of the gap's container in order without `moving`'s, read lazily: a gap near the top reads the rows
    /// up to it, never a copy of every row of the section. A group's members are its own rows only.
    private static func members(section: SectionID, group: GroupID?, in sections: [SidebarRowSection], moving: Set<String>)
        -> LazyFilterSequence<LazyMapSequence<[SidebarNode], SidebarNode.ID>>? {
        guard let section = sections.first(where: { $0.id == section }) else { return nil }
        let nodes: [SidebarNode]
        if let group {
            guard let found = section.nodes.lazy.compactMap({ node -> SidebarGroup? in
                if case let .group(value) = node { return value }
                return nil
            }).first(where: { $0.id == group }) else { return nil }
            nodes = found.members.map { member in
                switch member {
                case let .workspace(workspace): .workspace(workspace)
                case let .item(item): .item(item)
                }
            }
        } else { nodes = section.nodes }
        return nodes.lazy.map(\.id).filter { id in
            if case let .workspace(workspace) = id { return !moving.contains(workspace.rawValue) }
            return true
        }
    }
}
