import CmuxNextBridge
import CmuxNextFocus
import CmuxNextLayout

/// A pane that closes as a whole (its last tab, or Close Pane) leaves its layout in the key's
/// turn, with the even sizes the close leaves: the next frame shows its neighbours in its space,
/// not the frame after the daemon's echo. The daemon still decides: a refused close brings
/// the pane back.
extension PaneController {
    /// Shows this pane's close now; nil when the layout leaves it to the daemon's tree (the
    /// screen's last pane, a zoomed screen). A column's only pane takes its column, a row's only
    /// pane its row.
    ///
    /// The focus coordinator gets the topology without this pane now, focused or not, so it never
    /// holds a pane the window no longer shows. When this pane had the focus, the focus reducer
    /// picks its successor, as for any close (`layout.closeFocus` and this window's focus history,
    /// close-focus.md), among the panes still shown: keys never go to a pane that left, and the
    /// daemon's echo finds the focus where its own topology would put it. No pane is named here (a
    /// run that may not move the view still has the focus taken off the closed pane: a topology is
    /// no view change). The layout makes no pick of its own (`movesFocus: false`): it shows the reducer's.
    func showPaneClose() -> PendingPaneClose? {
        // The held topology, what this turn queued built while this pane still shows (else it lacks the pane and its moved tabs).
        guard let workspace, case let held = workspace.focus.currentState().topology, case let store = daemon.store,
              let close = workspace.layoutModel.showPaneClose(layoutPaneID, movesFocus: false) else { return nil }
        // Sent with this pane taken out: no rebuild over every pane (the echo's apply sends the close's one
        // built topology, the perf gate's split budget); its tabs the store shows in another pane (moves of
        // this turn) go there, with the store's kind. A background close updates it too: a later close of
        // the focused pane, before this one's echo, must not pick this hidden pane.
        // The siblings are the shown layout's, which no longer has this pane (and the daemon's tree will not).
        if held.contains(pane: paneKey) { workspace.focus.send(.topology(held.removing(pane: paneKey, siblings: workspace.shownCloseSiblings) { tab in store.tab(idOrResource: tab.id).flatMap { model in
            store.pane(holding: model).flatMap { $0 === pane ? nil : workspace.pane(for: $0.handle)?.paneKey }.map { (pane: $0, tab: FocusTopology.Tab(id: tab.id, surface: tab.surface, kind: .of(model))) } } })) }
        // The layout (ring, camera) shows the reducer's pane in this frame, with or without the window's applier, whatever it had.
        if let pane = workspace.focus.state.pane, pane != paneKey { workspace.layoutModel.focus(LayoutPaneID(pane), notify: false) }
        // The view's springs take the hidden pane now and the next frame tick presents it once (S1B, as a resize key);
        // the daemon's echo is the close's one apply and topology (the perf gate's split budget).
        workspace.layoutView.syncWithModelForNextFrame()
        return close
    }

    /// The close's outcome: a refused close shows the pane again; an accepted one lets the next
    /// snapshot say what is true.
    func finishPaneClose(_ close: PendingPaneClose?, failed: Bool) {
        guard let close, let workspace else { return }
        if failed {
            workspace.layoutModel.cancelPaneClose(close)
            workspace.applyCurrent()
        } else {
            workspace.layoutModel.settlePaneClose(close)
        }
    }
    func holdsRelease(of key: String, _ release: @escaping @MainActor () -> Void) -> Bool { workspace?.layoutView.afterClosing(layoutPaneID, id: key, release) == true } // a closing pane's release waits for its landing
}
