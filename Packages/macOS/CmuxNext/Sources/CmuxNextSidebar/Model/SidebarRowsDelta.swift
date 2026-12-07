/// What changed between two calls that set the sidebar's sections, said by the producer of the rows, so the model
/// need not find it by comparing every node.
///
/// The contract of a delta with ``other`` false: every node of the new sections whose id the delta does not name is
/// the same value, in the same section and relative order, as in the previous call's sections. A producer that
/// cannot vouch for that passes no delta, or ``other`` true ("something this cannot name changed too").
public nonisolated struct SidebarRowsDelta: Sendable, Equatable {
    /// Workspaces whose row's content changed and whose place did not.
    public var changed: Set<WorkspaceID>
    /// Nodes that left: closed, or the first half of a move.
    public var removed: [SidebarNode.ID]
    /// Nodes that came, in apply order; a move is one ``removed`` and one placed.
    public var placed: [Placement]
    /// Something this delta cannot name changed too.
    public var other: Bool

    /// Where a node goes: in `section`, after `after` (nil: first).
    public struct Placement: Sendable, Equatable {
        public var node: SidebarNode.ID
        public var section: SectionID
        public var after: SidebarNode.ID?

        public init(node: SidebarNode.ID, section: SectionID, after: SidebarNode.ID?) {
            (self.node, self.section, self.after) = (node, section, after)
        }
    }

    public init(changed: Set<WorkspaceID> = [], removed: [SidebarNode.ID] = [], placed: [Placement] = [], other: Bool = false) {
        (self.changed, self.removed, self.placed, self.other) = (changed, removed, placed, other)
    }
}
