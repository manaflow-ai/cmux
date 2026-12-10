import Foundation

extension SidebarDocProjection {
    /// This projection with `item`, a workspace member of a group, pinned (`pinned`) or unpinned inside its group, as
    /// the reducer places it (pinning-DESIGN.md): a pin goes to the end of the group's pinned members, an unpin right
    /// under them, first among the unpinned ones. Both are the same slot, the count of the other pinned members. A sorted
    /// group takes that document order too: its sort applies when its rows are listed. Nil where that rule alone does
    /// not say the place: a member that is no group's, already in the asked state, or archived (a pin brings it back
    /// first); a group with url, tab or app members or groups inside it (they share the members' order). The projection
    /// the mirror makes later then shows the change.
    ///
    /// The rule is the reducer's (`pinned_side` and `unpin` in cmux-layout-reducer `sidebar_doc`). It is read here
    /// because the app links a pinned build of the reducer's library: a reducer call answering a group's members can
    /// replace it once a library that has one is pinned.
    ///
    /// A person's Pin or Unpin of a group member shows this in the press's turn (`SidebarDocStore.setPinned`), with no
    /// projection made: the mirror's own projection, made off the main actor, confirms it and draws the same rows.
    func pinningInGroup(item: String, pinned: Bool) -> SidebarDocProjection? {
        guard pinnedInGroup.contains(item) != pinned, !archived.contains(item) else { return nil }
        var copy = self
        for (session, nodes) in machines {
            for (index, node) in nodes.enumerated() {
                guard case var .group(group) = node, group.memberItems.contains(item) else { continue }
                guard repin(&group, item: item, pinned: pinned) else { return nil }
                copy.machines[session]?[index] = .group(group)
                copy.pinnedInGroup = pinned ? pinnedInGroup.union([item]) : pinnedInGroup.subtracting([item])
                return copy
            }
        }
        for (index, var group) in bandGroups.enumerated() where group.memberItems.contains(item) {
            guard repin(&group, item: item, pinned: pinned) else { return nil }
            copy.bandGroups[index] = group
            copy.pinnedInGroup = pinned ? pinnedInGroup.union([item]) : pinnedInGroup.subtracting([item])
            return copy
        }
        return nil
    }

    /// Moves `item` to the slot after `group`'s other pinned members. False where the rule does not decide the place.
    private func repin(_ group: inout Group, item: String, pinned: Bool) -> Bool {
        guard group.listed.isEmpty, !hasGroups(inside: group.id),
              group.memberItems.count == group.members.count,
              let from = group.memberItems.firstIndex(of: item) else { return false }
        let ref = group.members[from]
        var items = group.memberItems, refs = group.members
        items.remove(at: from)
        refs.remove(at: from)
        // The pinned members lead the group: the slot is the length of their run.
        let slot = items.prefix { pinnedInGroup.contains($0) }.count
        guard items.dropFirst(slot).allSatisfy({ !pinnedInGroup.contains($0) }) else { return false }
        items.insert(item, at: slot)
        refs.insert(ref, at: slot)
        (group.memberItems, group.members) = (items, refs)
        let open = Set(group.openMembers)
        group.openMembers = refs.filter(open.contains)
        return true
    }

    /// Whether any group sits inside the group `id`.
    private func hasGroups(inside id: String) -> Bool {
        let nested = { (group: Group) in group.parent == id }
        if bandGroups.contains(where: nested) { return true }
        return machines.values.contains { nodes in
            nodes.contains { node in
                if case let .group(group) = node { return nested(group) }
                return false
            }
        }
    }
}
