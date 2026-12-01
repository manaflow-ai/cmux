import Foundation

extension SidebarModel {
    /// Every workspace in visual order.
    public var allWorkspaces: [SidebarWorkspace] { sections.flatMap(\.workspaces) }
    /// The rows a position-based pick (Cmd+1…9, next/previous sidebar tab,
    /// select first/last, arrow keys) may land on: every row but
    /// placeholders, which are no workspace yet.
    public var selectableWorkspaces: [SidebarWorkspace] { allWorkspaces.filter { !$0.rowState.isPending } }

    /// Each child's parent title (`SidebarLayoutOptions.parentTitles`) for the session tree's `parents`: one row lookup
    /// per parent through `rowIndex`, not a walk of every row, and none while the rows and the tree are unchanged.
    /// Every layout pass asks; each walked every row before (51 ms in `SidebarListView.reload`, Leo's NIGHTLY 2026-12-01).
    public func parentTitles(_ parents: [WorkspaceID: WorkspaceID]) -> [WorkspaceID: String] {
        guard !parents.isEmpty else { return [:] }
        if let cached = parentTitlesCache, cached.revision == contentRevision, cached.parents == parents { return cached.titles }
        var titles: [WorkspaceID: String] = [:]
        for parent in Set(parents.values) { if let row = workspace(parent) { titles[parent] = row.title } }
        let result = parents.compactMapValues { titles[$0] }
        parentTitlesCache = (contentRevision, parents, result)
        return result
    }
}
