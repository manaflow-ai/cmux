/// The item order of one space and what it was made from. A space switch sets the sections anew, which moves
/// `sectionsRevision`, so the revision cannot say that a space's rows are the ones it was left with: the rows can.
nonisolated struct SidebarSpaceItemOrder: Sendable {
    var inputs: SidebarItemOrderInputs
    var sections: [SidebarSection]
    var order: SidebarItemOrder
}

extension SidebarModel {
    /// The order the space had when it was shown before, when it still holds: every other input is the same, and no
    /// row was added, removed, moved, folded or changed in a way that moves it. One compare per row, no layout: the
    /// compare the list's kept page makes for the same switch (`SidebarListView.takeSpacePage`). Nil for any other
    /// change and for any doubt; the order is then made anew.
    func keptItemOrder(_ inputs: SidebarItemOrderInputs) -> SidebarItemOrder? {
        guard let room = inputs.room, let kept = modelCaches.spaceItemOrders[room], inputs.filterText.isEmpty else { return nil }
        var (was, now) = (kept.inputs, inputs)
        (was.sectionsRevision, now.sectionsRevision) = (0, 0)
        guard was == now, let changes = SidebarSection.rowContentChanges(from: kept.sections, to: sections) else { return nil }
        guard !changes.isEmpty else { return kept.order }
        // Group by Status, Recents and the session tree place rows by their content.
        guard !groupsByStatus, !grouping.groupsByRecents, inputs.treeShape == nil else { return nil }
        for change in changes {
            // A create that went live is a stop from then on.
            guard change.old.rowState.isPending == change.new.rowState.isPending,
                  !Self.movesRows(from: change.old, to: change.new, groupsByFolder: groupsByFolder,
                                  settles: settlesFinished, foldsDone: foldsDone),
                  change.old.title == change.new.title || !Self.isSoleMember(change, in: kept.sections) else { return nil }
        }
        return kept.order
    }

    /// Keeps `order` for the space it is of, and drops the orders of spaces the model no longer has.
    func keepItemOrder(_ order: SidebarItemOrder, _ inputs: SidebarItemOrderInputs) {
        let live = Set(profiles.map(\.id))
        modelCaches.spaceItemOrders = modelCaches.spaceItemOrders.filter { live.contains($0.key) }
        guard let room = inputs.room, live.contains(room), inputs.filterText.isEmpty else { return }
        modelCaches.spaceItemOrders[room] = SidebarSpaceItemOrder(inputs: inputs, sections: sections, order: order)
    }

    /// Whether `change`'s row is the one member of its group: a new title may then change the group's rows
    /// (`SidebarLayout+SoleMember`).
    private static func isSoleMember(_ change: SidebarRowContentChange, in sections: [SidebarSection]) -> Bool {
        guard change.path.member != nil, case let .group(group) = sections[change.path.section].nodes[change.path.node] else { return false }
        return group.members.count == 1
    }
}
