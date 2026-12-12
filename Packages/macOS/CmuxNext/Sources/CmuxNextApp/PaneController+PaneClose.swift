import CmuxNextBridge
import CmuxNextFocus
import CmuxNextLayout
import CmuxNextTabs

/// A pane that closes as a whole (its last tab, or Close Pane) leaves its layout in the key's
/// turn, with the even sizes the close leaves: the next frame shows its neighbours in its space,
/// not the frame after the daemon's echo. The daemon still decides: a refused close brings
/// the pane back.
extension PaneController {
    /// A browser or terminal hide shows its pane leaving; a refused close restores its selection and focus.
    func hiddenClosePresentation(emptied: Bool? = nil, keeping: StripTabID? = nil) -> @MainActor (Bool) -> Void {
        let selected = stripModel.selectedID, focused = isFocusedInWorkspace
        return { [self] restored in
            apply(snapshot())
            if !restored, let keeping, stripModel.tab(keeping) != nil { select(keeping) }
            if !restored, emptied ?? stripModel.tabs.isEmpty { _ = showPaneClose() }
            if restored, !stripModel.tabs.isEmpty, let workspace, workspace.layoutModel.withdrawPaneClose(layoutPaneID) {
                workspace.applyCurrent()
                if focused { workspace.layoutModel.focus(layoutPaneID, notify: false); PaneHandlers.focus(layoutPaneID, in: workspace) }
            }
            if restored, let selected { applySelection(selected) }
        }
    }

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
    /// no view change).
    func showPaneClose(sizedByDaemon: Bool = true) -> PendingPaneClose? {
        guard let workspace else { return nil }
        return beginDeferredPaneClose(for: self, in: workspace, sizedByDaemon: sizedByDaemon)
    }

    /// The close's outcome: a refused close shows the pane again and restores focus when this pane was
    /// focused at the press and no newer user intent moved focus meanwhile (matching ``TabCloseGuard``);
    /// an accepted one lets the next snapshot say what is true.
    func finishPaneClose(_ close: PendingPaneClose?, failed: Bool) {
        guard let close, let workspace else { return }
        completeDeferredPaneClose(close, failed: failed, for: self, in: workspace)
    }
    func holdsRelease(of key: String, _ release: @escaping @MainActor () -> Void) -> Bool { workspace?.layoutView.afterClosing(layoutPaneID, id: key, release) == true } // a closing pane's release waits for its landing
}

@MainActor
private func beginDeferredPaneClose(for controller: PaneController, in workspace: WorkspaceContentController, sizedByDaemon: Bool) -> PendingPaneClose? {
    // The held topology, what this turn queued built while this pane still shows (else it lacks the pane and its moved tabs).
    let held = workspace.focus.currentState().topology
    let focused = controller.isFocusedInWorkspace
    let generation = workspace.focus.state.generation
    let outer = workspace.layoutModel.closeFocus.beginDefer()
    let close = workspace.layoutModel.showPaneClose(controller.layoutPaneID, sizedByDaemon: sizedByDaemon)
    workspace.layoutModel.closeFocus.endDefer(outer)
    guard let close else { return nil }
    if focused { workspace.layoutModel.closeFocus.rememberClosed(close, generation: generation) }
    let store = controller.daemon.store, paneKey = controller.paneKey, paneModel = controller.pane
    // Sent with this pane taken out: no rebuild over every pane (the echo's apply sends the close's one
    // built topology, the perf gate's split budget); its tabs the store shows in another pane (moves of
    // this turn) go there, with the store's kind. A background close updates it too: a later close of
    // the focused pane, before this one's echo, must not pick this hidden pane.
    if held.contains(pane: paneKey) {
        workspace.focus.send(.topology(held.removing(pane: paneKey) { tab in
            store.tab(idOrResource: tab.id).flatMap { model in
                store.pane(holding: model).flatMap { $0 === paneModel ? nil : workspace.pane(for: $0.handle)?.paneKey }
                    .map { (pane: $0, tab: FocusTopology.Tab(id: tab.id, surface: tab.surface, kind: .of(model))) }
            }
        }))
    }
    // The layout shows the reducer's pick in this frame, with or without the window's applier.
    if focused, let pane = workspace.focus.state.pane, pane != paneKey {
        workspace.layoutModel.focus(LayoutPaneID(pane), notify: false)
    }
    // The view's springs take the hidden pane now and the next frame tick presents it once (S1B, as a resize key);
    // the daemon's echo is the close's one apply and topology (the perf gate's split budget).
    workspace.layoutView.syncWithModelForNextFrame()
    return close
}

@MainActor
private func completeDeferredPaneClose(_ close: PendingPaneClose, failed: Bool,
                                       for controller: PaneController, in workspace: WorkspaceContentController) {
    let closedGeneration = workspace.layoutModel.closeFocus.takeClosed(close)
    guard failed else {
        workspace.layoutModel.settlePaneClose(close)
        return
    }
    let wasPending = workspace.layoutModel.isClosing(close.pane)
    workspace.layoutModel.cancelPaneClose(close)
    let restored = wasPending && !workspace.layoutModel.isClosing(close.pane)
    workspace.applyCurrent()
    guard restored, let closedGeneration, !workspace.isParked,
          workspace.focus.state.generation == closedGeneration,
          workspace.focus.state.topology.contains(pane: controller.paneKey),
          workspace.layoutModel.screen(containing: controller.layoutPaneID) != nil else { return }
    workspace.focus.send(.focusPane(controller.paneKey, source: .programmatic))
    guard workspace.focus.state.pane == controller.paneKey else { return }
    workspace.layoutModel.focus(controller.layoutPaneID, notify: false)
    workspace.layoutView.syncWithModel()
}
