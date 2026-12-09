import CmuxNextLayout

/// A tab that changes panes with a layout change does so in the pass that shows the change: its one view stays, whole, in the pane that shows it until then (`ScreenContentView+PlaceWork` has the why).
extension PaneController {
    /// The other pane of this workspace that has `key`'s view: it shows it, or it let it go and no pane took it since.
    private func paneHolding(_ key: String) -> PaneController? { (services.cache.lastPresenter(of: key) as? PaneController).flatMap { $0 !== self && $0.workspace === workspace ? $0 : nil } }
    /// Whether a show of `key` here waits for that pass, which then runs it. A tab: its view is with another pane (`whileShown`: one that still shows it), and this pane is new and not placed yet, or that pane leaves. No tab: the layout took this pane out, and the tab it still shows lives in another pane now (a move, not a close): it keeps that tab until the pass, never an empty pane.
    @discardableResult func waitsForItsPass(_ key: String?, whileShown: Bool = true) -> Bool {
        guard let key else { return (currentTabKey.flatMap { daemon.store.tab(id: $0) }.flatMap(daemon.store.pane(holding:)).map { $0.id != pane.id } ?? false) && workspace?.layoutView.beforePlacing(layoutPaneID, .swap) { [weak self] in self?.showSelected() } == true }
        guard key != takesAtPlace, let source = paneHolding(key), let layout = workspace?.layoutView, !whileShown || (!source.isSuspended && source.currentTabKey == key) else { return false }
        return layout.beforePlacing(layoutPaneID, .take) { [weak self] in self?.takeAtItsPass() } || (whileShown && layout.beforePlacing(source.layoutPaneID, .take) { [weak self] in self?.takeAtItsPass() })
    }
    /// That pass begins: the selected tab shows here now, taken from the pane that has its view whether or not that pane's next tab is ready (`canTakeContent` waits a frame for it: a first frame with no content). A tab no pane has any more shows by the frame rule.
    private func takeAtItsPass() {
        guard !isSuspended, workspace?.panes[layoutPaneID] === self, let key = stripModel.selectedID?.rawValue, key != currentTabKey else { return } // parked, gone before the pass, or shown
        guard paneHolding(key) != nil else { return services.presentation.setNeedsShowSelected(self) }
        takesAtPlace = key; showSelected(); takesAtPlace = nil
        if currentTabKey == key { services.presentation.cancel(self) } // shown: a show queued for the next frame has nothing left to do
    }
}
