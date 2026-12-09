import CmuxNextBridge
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
    /// A drop on a pane's edge took the tab this pane shows to the pane that drop makes, and this pane keeps another (`next`): what it shows stays as it stood at the drop until the pass that first places the new pane. The tab's view stays over the next tab's, which goes in unseen and draws at the size the change gives this pane (`PanePaintHold.begin`, `untilTold`), and the tab row stays (`TabStripSyncHold.holdRow()`); that pass then shows this pane's next tab and the new pane with the dropped tab in one frame. Not for a web tab on either side.
    func holdForDrop(next: String?) { guard !isSuspended, let shown = currentTabKey, let next, next != shown, services.cache.browsers[shown] == nil, !next.hasPrefix(LocalBrowserTab.prefix), pane.tabs.first(where: { $0.id == next })?.kind != .browser, let workspace, let home = daemon.store.tab(id: shown).flatMap(daemon.store.pane(holding:)).flatMap({ workspace.handles.paneIDs[$0.handle] }), home != layoutPaneID, workspace.panes[home] == nil ? workspace.isApplying && workspace.layoutModel.activeScreen?.contains(home) == true : workspace.layoutView.awaitsFirstPlace(home) else { return }; dropHome = home; view.stripView.syncHold.holdRow(); if !workspace.isApplying { armDropHold() } }
    /// Keeps that hold's end for the pass that first places the new pane, as the pass's swap (after its take): no timer, the pass has the layout's own bound. An apply arms it at its end, once the new pane is made. No such pass is coming (the pane was not made, or is placed already): the hold ends now and this pane shows as it would without it.
    func armDropHold() { guard let home = dropHome else { return }; dropHome = nil; if workspace?.layoutView.beforePlacing(home, .swap, { [weak self] in self?.endDropHold() }) != true { endDropHold() } }
    private func endDropHold() { if view.paintHold.endsOnlyWhenTold { view.endPaintHold() } else { view.stripView.syncHold.releaseRow(of: view.stripView) } }
}
