/// One row per workspace id. Rows are keyed by workspace id (`SidebarRowKey.workspace`), and the list keeps one
/// row view per key, so a second row with the same id drew nothing: a blank slot in the list, and the one view
/// showed either row's content. Cloud machines made from one image share that image's workspace ids, so several
/// Cloud sections listed the same id (Leo 2026-10-29: "the rendering gets borked there too :(").
nonisolated extension SidebarLayout {
    /// `sections` with each workspace id listed once, by the first section that lists it (this Mac's sections come
    /// first, so a remote copy never hides a local row). Without a repeated id, `sections` as they are.
    static func listingEachWorkspaceOnce(_ sections: [SidebarSection]) -> [SidebarSection] {
        // The section each repeated id stays in: the first one that listed it.
        SidebarLayoutFastPaths.listingEachWorkspaceOnce(sections)
    }
}
