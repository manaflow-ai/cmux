import CmuxNextSettings

extension NewWorkspaceDefaultSlot {
    /// The setting puts a new workspace after the current row (`workspaces.newPlacement` `afterCurrent`).
    nonisolated public var placesAfterCurrent: Bool { placement == .afterCurrent }

    /// This rule for a create that places itself from the window's current workspace (`fromCurrent`) or not: one that
    /// does not drops the current anchor, except under `afterCurrent`, which always places after it.
    nonisolated public func anchored(fromCurrent: Bool) -> NewWorkspaceDefaultSlot {
        var rule = self
        if !fromCurrent, placement != .afterCurrent { rule.current = nil }
        return rule
    }

    /// This rule with its `current` read through creates whose row a close took before the window listed them:
    /// `taken(id)` is such a create's own rule (nil for any other workspace). The window goes on showing that create
    /// until its close lands, so a press then names it, and no row lists it: the new row was drawn at the top of the
    /// list, above the header of the group it goes to, and each press after it stacked there. It stands for the row its
    /// own create was placed by, so the new workspace goes where that one would have gone. A chain is read to its end.
    nonisolated public func current(through taken: (String) -> NewWorkspaceDefaultSlot?) -> NewWorkspaceDefaultSlot {
        var rule = self, seen: Set<String> = []
        while let id = rule.current, seen.insert(id).inserted, let earlier = taken(id) {
            (rule.current, rule.currentMachine, rule.currentGaps) = (earlier.current, earlier.currentMachine, earlier.currentGaps)
        }
        return rule
    }
}
