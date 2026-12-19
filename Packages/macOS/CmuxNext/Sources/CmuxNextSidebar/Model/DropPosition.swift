import Foundation

/// An insertion point in the sidebar tree.
///
/// `index` counts siblings in the target container *after the moved items
/// are removed*. That makes a position independent of where the items came
/// from, so the same value works for drag, keyboard reorder, and the daemon.
public nonisolated struct DropPosition: Hashable, Sendable {
    public var section: SectionID
    /// Target group, or nil for the section's top level.
    public var group: GroupID?
    public var index: Int

    public init(section: SectionID, group: GroupID? = nil, index: Int) {
        self.section = section
        self.group = group
        self.index = index
    }

    /// This place as the document rests rows dropped at it among a group's members. A group lists its pinned members
    /// first (the reducer's `pinned_side`): rows that keep a pin in the group rest no lower than the end of that run,
    /// and rows without one no higher. A drag's gap opens here, so the gap is where the release lands. A place
    /// outside a group is its own.
    ///
    /// - Parameters:
    ///   - pinnedRun: How many of the group's members are pinned in it, the moved rows aside.
    ///   - keepsPin: Whether the moved rows keep a pin in the group (a member pinned in a group, a pinned workspace
    ///     of the Pinned band).
    public func resting(pinnedRun: Int, keepsPin: Bool) -> DropPosition {
        guard group != nil else { return self }
        var rested = self
        rested.index = keepsPin ? min(index, pinnedRun) : max(index, pinnedRun)
        return rested
    }
}

/// What a drag would do if released now.
public nonisolated enum DropTarget: Hashable, Sendable {
    /// Insert at a position; a live gap opens there.
    case position(DropPosition)
    /// Append into a collapsed group; its header highlights instead of a gap.
    case intoGroup(GroupID)
    /// Onto the middle of a loose workspace row: the dragged workspaces and
    /// that one become a new group. The row highlights; nothing moves.
    case ontoWorkspace(WorkspaceID)
}

/// What collapses.
public nonisolated enum CollapseTarget: Hashable, Sendable {
    case section(SectionID)
    case group(GroupID)
}
