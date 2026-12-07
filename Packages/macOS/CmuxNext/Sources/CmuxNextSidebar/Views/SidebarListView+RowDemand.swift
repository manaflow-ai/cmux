import AppKit

/// No view is given a row that waits in the row feed (``SidebarRowDemand``).
///
/// The feed maps what the list draws first and the other rows in slices, so after a change every row reads, most rows
/// of a large window are older than their stores for some frames. Two things keep that off the screen:
///
/// - ``windowWorkspaces()`` is the feed's window. Each frame's flush maps its `drawn` rows whatever else waits: the
///   workspace rows in the realization rect and the rows that have a view. Its `counted` rows go first in the
///   frame's slice: the members of each group whose header is in the rect, since a header draws its members' unread
///   total and most urgent state, also for members that have no row (a folded group) or are far below. A header's
///   total is so right in the next frame when up to a slice of rows changed, and within `ceil(members / slice)`
///   frames after a write every row reads; the frame's cost never follows the size of a group.
/// - A row that comes into the rect is asked for before it is drawn: a scroll and a reload ask for all of them in one
///   batch (``askForRows(of:in:)``), and ``currentRow(_:_:)`` asks for the one row in `configure`, the one place a
///   workspace reaches a row view, so a path that realizes rows by itself (a fold, a drag's layout) is covered too.
extension SidebarListViewComponents {
    /// The feed's window: `drawn`, the workspaces whose rows this list draws now (in the realization rect, or with a
    /// view), and `counted`, the members of the groups whose header is among them.
    func windowWorkspaces() -> (drawn: [WorkspaceID], counted: [WorkspaceID]) {
        let rect = realizationRect()
        var drawn = rect.isNull ? [] : drawnWorkspaces(of: displayed, in: rect), counted: [WorkspaceID] = []
        if !rect.isNull {
            for index in displayed.rowIndices(from: rect.minY, to: rect.maxY) {
                if case let .group(id) = displayed.rows[index].key { counted += headerMembers(id) }
            }
        }
        for key in rowViews.keys {
            if case let .workspace(id) = key { drawn.append(id) }
        }
        return (drawn, counted)
    }

    /// The workspaces whose rows `layout` has in `rect`.
    func drawnWorkspaces(of layout: SidebarLayout, in rect: NSRect) -> [WorkspaceID] {
        layout.rowIndices(from: rect.minY, to: rect.maxY).compactMap { index in
            if case let .workspace(id) = layout.rows[index].key { id } else { nil }
        }
    }

    /// The workspaces group `id`'s header counts: its own and its subgroups' (`configure`'s roll-up).
    func headerMembers(_ id: GroupID) -> [WorkspaceID] {
        (groupSubtrees[id] ?? [id]).flatMap { groups[$0]?.workspaces.map(\.id) ?? [] }
    }

    /// Maps the waiting rows among `ids` now; true when it mapped one. A patch that moves rows writes none in place
    /// (`SidebarModel.patchWorkspaces`): the list takes those rows from the model here, so the views it configures
    /// next are current, and the rows lay out again in this frame (`moved`).
    @discardableResult
    func askFeed(_ ids: [WorkspaceID]) -> Bool {
        let structure = model.structureRevision
        guard rowDemand.ask(ids) else { return false }
        guard model.structureRevision != structure else { return true }
        for id in ids { if let row = model.workspace(id) { workspaces[id] = row } }
        rowDemand.moved?()
        return true
    }

    /// Before the rows of `layout` in `rect` are drawn: the ones that wait are mapped, in one batch.
    func askForRows(of layout: SidebarLayout, in rect: NSRect) {
        guard rowDemand.isBehind, !rect.isNull else { return }
        askFeed(drawnWorkspaces(of: layout, in: rect))
    }

    /// Row `index` of `layout` as the shown layout has it: its content as a map asked for in this apply left it.
    func shownSlot(_ index: Int, of layout: SidebarLayout) -> SidebarRow {
        let row = layout.rows[index]
        guard displayed.rows.indices.contains(index), displayed.rows[index].key == row.key else { return row }
        return displayed.rows[index]
    }

    /// Workspace `id` and its row `row` for a row view, mapped first when it waits. The row's content is then the
    /// shown layout's (the patch wrote it there), at the place `row` has; a change of height keeps `row`'s content
    /// until the reload that the patch asked for.
    func currentRow(_ id: WorkspaceID, _ row: SidebarRow) -> (SidebarWorkspace, SidebarRow)? {
        guard askFeed([id]) else { return workspaces[id].map { ($0, row) } }
        guard let ws = workspaces[id] else { return nil }
        var slot = row
        if let shown = displayed.row(for: row.key), shown.height == row.height, var content = shown.content {
            content.treeDepth = row.content?.treeDepth ?? 0
            (content.treeFold, content.rollUp) = (row.content?.treeFold, row.content?.rollUp)
            slot.content = content
        }
        return (ws, slot)
    }
}

extension SidebarRowFeed {
    /// Makes `sidebar`'s list this feed's window: a flush maps the rows the list draws first, and the list asks for a
    /// waiting row before it draws it. The app calls it once for a window's feed and sidebar.
    public func draws(in sidebar: SidebarView) {
        window = { [weak sidebar] in sidebar?.list.windowWorkspaces() ?? ([], []) }
        sidebar.list.rowDemand.feed = self
        sidebar.list.rowDemand.moved = { [weak sidebar] in sidebar?.renderInFrame() }
    }
}
