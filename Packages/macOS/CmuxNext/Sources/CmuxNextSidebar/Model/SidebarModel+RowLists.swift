extension SidebarModel {
    /// `allWorkspaces` and `selectableWorkspaces`, made once per `contentRevision`: every write of the rows (a structural
    /// set, a fold, a row patch) moves it, so a cached list never shows an old row.
    private var rowLists: (all: [SidebarWorkspace], selectable: [SidebarWorkspace]) {
        access(keyPath: \.sections)
        if let cached = rowListCache, cached.revision == contentRevision { return (cached.all, cached.selectable) }
        let all = sections.flatMap(\.workspaces)
        let selectable = all.filter { !$0.rowState.isPending }
        rowListCache = (contentRevision, all, selectable)
        return (all, selectable)
    }

    /// Every workspace in visual order: made once per write of the rows, so a reader after it (Cmd+1…9, next/previous
    /// sidebar tab, a close's successor) copies no row (`SidebarPositionPickCostTests`).
    public var allWorkspaces: [SidebarWorkspace] { rowLists.all }

    /// The rows a position-based pick (Cmd+1…9, next/previous sidebar tab,
    /// select first/last, arrow keys) may land on: every row but
    /// placeholders, which are no workspace yet. Made once per write of the rows, like `allWorkspaces`.
    public var selectableWorkspaces: [SidebarWorkspace] { rowLists.selectable }
}
