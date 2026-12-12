/// What closing a workspace does to a window's docks (Austin 2026-12-10: "after i cmd w the last dock thing, it like
/// moves my workspace to the first unpinned workspace"). A docked workspace is a dock, not a sidebar row: its last tab
/// closing keeps it on the empty Dock page (`TabCloseKind` treats it as Home; `EmptyWorkspaceRepair.keepsEmpty`), and
/// a docked workspace that does close hands the window back to the stage, never to a sidebar neighbor.
public nonisolated extension WindowDocks {
    /// The workspace a window should show when the workspace `closing` it shows (`shown`) leaves: its stage when
    /// `closing` is docked (`stage(focused:previous:recency:listed:)` over the members left), else nil (the
    /// sidebar's neighbor rule decides).
    func successor(closing: [String], shown: String?, previous: String?, recency: [String], listed: [String]) -> String? {
        guard let shown, closing.contains(shown), isDocked(shown) else { return nil }
        let left = listed.filter { !closing.contains($0) }
        return stage(focused: nil, previous: previous, recency: recency.filter { !closing.contains($0) }, listed: left)
    }
}
