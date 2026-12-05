import Foundation

extension SidebarModel {
    // MARK: Selection (UI-local)

    /// The bridge's `.select` echo is singular, but these two local gestures have already
    /// established an intentional multi-selection that must survive the activation.
    private func select(_ id: WorkspaceID, preserving selection: Set<WorkspaceID>) {
        send(.select(id))
        if self.selection == [id] { self.selection = selection }
    }

    /// A placeholder row (a machine still connecting) is never selected,
    /// renamed, dragged or shown.
    public func isPlaceholder(_ id: WorkspaceID) -> Bool { workspace(id)?.rowState.isPending == true }
    /// A row this app is creating (`SidebarRowState.creating`): like a placeholder it is never selected, but it
    /// drags, and its drop is the slot the create takes once the daemon lists the workspace.
    public func isCreating(_ id: WorkspaceID) -> Bool { workspace(id)?.rowState == .creating }

    /// Plain click: select only `id` and activate it.
    public func click(_ id: WorkspaceID) {
        apply(RustSidebarModel.click(selectionState(reading: [id]), id: id))
    }

    /// Whether a click on `id` shows a workspace the window does not show now. The one test of a press that
    /// switches, for the list's rows and the rail's marks: such a press moves no key (`KeyNeutralPressTarget`).
    public func clickShowsAnotherWorkspace(_ id: WorkspaceID) -> Bool { !isPlaceholder(id) && shownWorkspaceID != id }

    /// The workspace the window shows: the active workspace, or the one a
    /// selected pinned tile names (its `SidebarItem.topItem`). Selection
    /// ranges start from it, as from a list row.
    public var shownWorkspaceID: WorkspaceID? {
        if let activeWorkspaceID { return activeWorkspaceID }
        guard case let .topItem(item)? = selectedItem else { return nil }
        return itemInfo[item]?.workspace
    }

    /// Cmd-click: toggle `id` in the selection without changing the active
    /// workspace, unless it is the only selected item.
    public func toggleSelection(_ id: WorkspaceID) {
        let listed = SidebarEdits.treeOrder(selection, in: sections)
        // Every selected row listed: no drawn-order read (the ordering rule's own first answer).
        let drawn = listed.count < selection.count ? drawnSelectionOrder() : []
        apply(RustSidebarModel.toggleSelection(selectionState(reading: [id]), id: id, listed: listed, drawn: drawn))
    }

    /// Shift-click: select the visual range from the anchor to `id`, across
    /// pinned and listed rows (`visibleOrder`). `adding` (Cmd-Shift-click)
    /// adds the range to the selection instead of replacing it, as classic does.
    public func extendSelection(to id: WorkspaceID, visibleOrder: [WorkspaceID], adding: Bool = false) {
        apply(RustSidebarModel.extendSelection(selectionState(reading: visibleOrder + [id]), to: id, visibleOrder: visibleOrder,
                                               adding: adding))
    }

    /// Arrow-key navigation over the visible rows; a row still being made
    /// (placeholder or creating) is stepped over. With Shift the selection is
    /// the range from the anchor to the new row, so going back shrinks it.
    public func moveActive(by delta: Int, extending: Bool, visibleOrder: [WorkspaceID]) {
        apply(RustSidebarModel.moveActive(selectionState(reading: visibleOrder), by: delta, extending: extending,
                                          visibleOrder: visibleOrder))
    }

    /// The selection state a gesture reads; `ids`: the rows it reads, of which the placeholders are `pending`.
    private func selectionState(reading ids: [WorkspaceID]) -> RustSidebarModel.SelectionState {
        RustSidebarModel.SelectionState(selection: selection.map(\.rawValue), anchor: selectionAnchor?.rawValue,
                                        extent: selectionExtent?.rawValue, shown: shownWorkspaceID?.rawValue,
                                        pending: ids.filter(isPlaceholder).map(\.rawValue))
    }

    /// Writes a gesture's answer, then sends its `.select` (a Shift arrow step sets the active workspace first).
    private func apply(_ answer: RustSidebarModel.Selected?) {
        guard let answer else { return }
        selection = Set(answer.selection.map { WorkspaceID($0) })
        selectionAnchor = answer.anchor.map { WorkspaceID($0) }
        selectionExtent = answer.extent.map { WorkspaceID($0) }
        if let active = answer.setActive { activeWorkspaceID = WorkspaceID(active) }
        guard let id = answer.select.map({ WorkspaceID($0) }) else { return }
        if answer.preserve { select(id, preserving: selection) } else { send(.select(id)) }
    }

    // MARK: List checks

    /// What a row verb on `id` (Close, Pin, Duplicate, Move Up/Down, from its menu or a key) acts
    /// on: the whole selection, in row order, when `id` is one of two or more selected rows;
    /// otherwise `id` alone.
    public func actionTargets(for id: WorkspaceID) -> [WorkspaceID] {
        let listed = SidebarEdits.treeOrder(selection, in: sections)
        // Every selected row listed: no drawn-order read (the ordering rule's own first answer).
        let drawn = listed.count < selection.count ? drawnSelectionOrder() : []
        return RustSidebarModel.actionTargets(selection, id: id, listed: listed, drawn: drawn) ?? [id]
    }

    /// What a close of `id` from its menu or a key closes (``actionTargets(for:)``).
    public func closeTargets(for id: WorkspaceID) -> [WorkspaceID] { actionTargets(for: id) }

    /// Opens the collapsed sections that hide workspace `id` (a machine or
    /// Pinned section, a document section), so the focused workspace has a
    /// row. A collapsed group stays closed: it draws its active member as its
    /// one row (`SidebarLayout.make`). Called on a selection change only, so
    /// the user can still collapse the section the focused workspace is in.
    func expandSections(hiding id: WorkspaceID) {
        // Each listing names its section by its index in `storedSections`.
        let listings = listedPaths(of: id).map { path -> RustSidebarModel.Listing in
            let section = storedSections[path.section]
            let layout: LayoutSectionID? = if case let .custom(custom) = section.kind { LayoutSectionID(custom.id) } else { nil }
            return RustSidebarModel.Listing(section: String(path.section),
                                            sectionCollapsed: collapsedSections.contains(section.id) || section.isCollapsed,
                                            layoutSection: layout?.rawValue,
                                            layoutCollapsed: layout.map(collapsedLayoutSections.contains) ?? false)
        }
        guard !listings.isEmpty, let opened = RustSidebarModel.expandSections(listings) else { return }
        let sectionIDs = Set(opened.sections.compactMap(Int.init).filter(storedSections.indices.contains).map { storedSections[$0].id })
        let layoutIDs = Set(opened.layoutSections.map { LayoutSectionID($0) })
        if !layoutIDs.isEmpty { collapsedLayoutSections.subtract(layoutIDs) }
        guard !sectionIDs.isEmpty else { return }
        collapsedSections.subtract(sectionIDs)
        setDisplayedSections(Self.folding(sections, collapsedSections))
    }
}
