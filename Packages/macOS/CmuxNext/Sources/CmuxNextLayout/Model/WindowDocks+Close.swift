/// What closing tabs or a workspace does to a window's docks (Austin 2026-12-10: "after i cmd w the last dock thing, it
/// like moves my workspace to the first unpinned workspace"). A docked workspace is a dock, not a sidebar row: its last
/// tab closing keeps it with the empty dock screen (the New Tab page's composer), and a docked workspace that does close
/// hands the window back to the stage, never to a sidebar neighbor.
public nonisolated extension WindowDocks {
    /// What a close that leaves workspace `id` with no tab does.
    enum LastTabClose: Hashable, Sendable {
        /// Not docked: the workspace closes, as Close Workspace does (`TabCloseKind.workspace`).
        case closeWorkspace
        /// Docked: the dock stays and shows its empty screen (a New Tab page opens before the tabs close).
        case keepWithComposer
        /// Docked and shown, and the closing tabs are already its empty screen: the dock at this edge hides (as
        /// ⌥⌘B), the workspace stays.
        case hideDock(DockEdge)
        /// Docked and hidden, and the closing tabs are its empty screen (a CLI close): nothing changes.
        case keepAsIs
    }

    /// The rule for a close that empties workspace `id`; `onlyComposers`: every closing tab is a New Tab page.
    func lastTabClose(of id: String, onlyComposers: Bool) -> LastTabClose {
        guard let dock = all.first(where: { $0.workspace == id }) else { return .closeWorkspace }
        guard onlyComposers else { return .keepWithComposer }
        return dock.hidden ? .keepAsIs : .hideDock(dock.edge)
    }

    /// The workspace a window should show when the workspace `closing` it shows (`shown`) leaves: its stage when
    /// `closing` is docked (`stage(focused:previous:recency:listed:)` over the members left), else nil (the
    /// sidebar's neighbor rule decides).
    func successor(closing: [String], shown: String?, previous: String?, recency: [String], listed: [String]) -> String? {
        guard let shown, closing.contains(shown), isDocked(shown) else { return nil }
        let left = listed.filter { !closing.contains($0) }
        return stage(focused: nil, previous: previous, recency: recency.filter { !closing.contains($0) }, listed: left)
    }
}
