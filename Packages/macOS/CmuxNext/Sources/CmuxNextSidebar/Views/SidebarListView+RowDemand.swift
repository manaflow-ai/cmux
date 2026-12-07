import AppKit

/// No view is given a row that waits in the row feed (``SidebarRowDemand``).
///
/// The feed maps what the list draws first and the other rows in slices, so after a change every row reads, most rows
/// of a large window are older than their stores for some frames. Two things keep that off the screen:
///
/// - ``windowWorkspaces()`` is the feed's window: each frame's flush maps these rows whatever else waits. It holds
///   the workspace rows in the realization rect, the rows that have a view, and the members of each group whose
///   header is among them: a header draws its members' unread total and most urgent state, also for members that
///   have no row (a folded group) or are far below (a long open one).
/// - A row that comes into the rect is asked for before it is drawn: a scroll and a reload ask for all of them in one
///   batch (``askForRows(of:in:)``), and ``currentRow(_:_:)`` asks for the one row in `configure`, the one place a
///   workspace reaches a row view, so a path that realizes rows by itself (a fold, a drag's layout) is covered too.
extension SidebarListViewComponents {
    /// The workspaces this list draws from now: the feed maps their rows in the frame they change.
    func windowWorkspaces() -> [WorkspaceID] {
        let rect = realizationRect()
        var ids = rect.isNull ? [] : drawnWorkspaces(of: displayed, in: rect)
        for key in rowViews.keys {
            switch key {
            case let .workspace(id): ids.append(id)
            case let .group(id): ids += headerMembers(id)
            default: continue
            }
        }
        return ids
    }

    /// The workspaces the rows of `layout` in `rect` draw from: each workspace row's, each group header's members.
    func drawnWorkspaces(of layout: SidebarLayout, in rect: NSRect) -> [WorkspaceID] {
        var ids: [WorkspaceID] = []
        for index in layout.rowIndices(from: rect.minY, to: rect.maxY) {
            switch layout.rows[index].key {
            case let .workspace(id): ids.append(id)
            case let .group(id): ids += headerMembers(id)
            default: continue
            }
        }
        return ids
    }

    /// The workspaces group `id`'s header counts: its own and its subgroups' (`configure`'s roll-up).
    func headerMembers(_ id: GroupID) -> [WorkspaceID] {
        (groupSubtrees[id] ?? [id]).flatMap { groups[$0]?.workspaces.map(\.id) ?? [] }
    }

    /// Maps the waiting rows among `ids` now; true when it mapped one. A change that moves rows shows in this frame.
    @discardableResult
    func askFeed(_ ids: [WorkspaceID]) -> Bool {
        let structure = model.structureRevision
        guard rowDemand.ask(ids) else { return false }
        if model.structureRevision != structure { rowDemand.moved?() }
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

    /// Group `id` for its header, its members mapped first when any waits.
    func currentGroup(_ id: GroupID) -> SidebarGroup? {
        if rowDemand.isBehind { askFeed(headerMembers(id)) }
        return groups[id] ?? model.group(id)
    }
}

extension SidebarRowFeed {
    /// Makes `sidebar`'s list this feed's window: a flush maps the rows the list draws first, and the list asks for a
    /// waiting row before it draws it. The app calls it once for a window's feed and sidebar.
    public func draws(in sidebar: SidebarView) {
        window = { [weak sidebar] in sidebar?.list.windowWorkspaces() ?? [] }
        sidebar.list.rowDemand.feed = self
        sidebar.list.rowDemand.moved = { [weak sidebar] in sidebar?.renderInFrame() }
    }
}
