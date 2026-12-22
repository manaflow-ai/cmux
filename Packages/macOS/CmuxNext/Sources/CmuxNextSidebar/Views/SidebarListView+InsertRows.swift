import AppKit

// Which rows an apply adds (`SidebarListView+Layout`'s `apply`): whether the rows below make room by the new row motion.
extension SidebarListViewComponents {
    /// `layout` is `old` with rows added and none taken away or moved past another: every row of `old` is still listed,
    /// in the same order. Only then do the rows below make room by the new row motion (`sidebar.insertMotion`); a
    /// change that also closes, hides or reorders rows moves them all as before.
    func onlyAdds(_ layout: SidebarLayout, to old: SidebarLayout) -> Bool {
        var last = -1
        for row in old.rows {
            guard let position = layout.position(of: row.key), position > last else { return false }
            last = position
        }
        return true
    }

    /// Every workspace row `layout` lists and `old` does not is a workspace the model did not hold at the last apply
    /// (`appliedSections`): a new one, not one a group's expand, a filter or "Show more" lists again. Reads the model's
    /// workspaces only when such a row exists, and then once.
    func opensOnlyNewWorkspaces(_ layout: SidebarLayout, from old: SidebarLayout) -> Bool {
        var known: Set<WorkspaceID>?
        for row in layout.rows {
            guard case let .workspace(id) = row.key, old.row(for: row.key) == nil else { continue }
            if known == nil { known = Set(appliedSections.flatMap(\.workspaces).map(\.id)) }
            if known?.contains(id) == true { return false }
        }
        return true
    }
}
