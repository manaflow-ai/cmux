import AppKit

/// Clears a released row drag preview when `set-row-heights` is rejected (e.g. `row-set-stale` or
/// `stale-layout-revision`), so the screen returns immediately to daemon heights instead of sticking.
public struct RowDragPreviewCleanup {
    public init() {}
    public static func clear(column: ColumnID, in root: LayoutRootView) {
        for view in root.screenViews.values where view.rowDragPreview?.column == column && view.activeDrag == nil {
            view.rowDragPreview = nil
            _ = view.reconcile(animated: false)
        }
    }
}

/// Immediately evicts retired zoom-covered pane hosts when a covered pane disappears from the daemon tree while zoomed.
enum ZoomedPaneEviction {
    static func syncLivePanes(_ screens: [LayoutScreen], in context: LayoutViewContext) {
        context.livePanes = Set(screens.flatMap(\.panes))
        for screen in screens where screen.zoomed {
            if let covered = screen.coveredPanes {
                releaseRetiredZoomedPanes(of: screen.id, keeping: Set(screen.panes).union(covered), in: context)
            }
        }
    }

    static func releaseRetiredZoomedPanes(of screen: ScreenID, keeping live: Set<PaneID>, in context: LayoutViewContext) {
        for (pane, entry) in context.retired where entry.screen == screen && entry.until == .zoom && !live.contains(pane) {
            context.retired[pane] = nil
            context.tearDown(entry.host)
            context.runClosingWork(of: pane)
        }
    }
}
