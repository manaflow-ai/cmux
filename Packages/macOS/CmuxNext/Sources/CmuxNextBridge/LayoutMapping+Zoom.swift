public import CmuxNextDaemon
public import CmuxNextLayout

extension LayoutMapping {
    /// Each of `shown`'s screens' panes that its zoom hides, in the daemon's order (empty for a screen with no zoom). A
    /// zoom shows its one pane alone, floating or not: ``map(_:)`` drops a zoomed screen's floating panes too, so they
    /// are hidden as well. They exist and are not shown; the focus history keeps them (close-focus.md, "Zoom").
    public static func hiddenByZoom(in workspace: WorkspaceModel, shown: [LayoutScreen]) -> [[String]] {
        shown.map { screen in
            guard screen.zoomed, let model = workspace.screens.first(where: { LayoutScreenID($0.id) == screen.id }) else { return [] }
            let visible = Set(screen.panes)
            return model.panes.map { LayoutPaneID($0.id) }.filter { !visible.contains($0) }.map(\.rawValue)
        }
    }
}
