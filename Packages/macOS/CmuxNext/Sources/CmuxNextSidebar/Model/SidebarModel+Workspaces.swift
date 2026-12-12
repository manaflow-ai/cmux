import Foundation

extension SidebarModel {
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
