import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextFocus
import CmuxNextLayout

/// A pane that closes as a whole (its last tab, or Close Pane) leaves its layout in the key's
/// turn, with the even sizes the close leaves: the next frame shows its neighbours in its space,
/// not the frame after the daemon's echo. The daemon still decides: a refused close brings
/// the pane back.
extension PaneController {
    /// Shows this pane's close now; nil when the layout leaves it to the daemon's tree (the
    /// screen's last pane). A zoomed tiled pane with siblings optimistically unzooms and closes.
    /// A column's only pane takes its column, a row's only pane its row.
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
    func holdsRelease(of key: String, _ release: @escaping @MainActor () -> Void) -> Bool { PaneHoldReleaseBridge.holdsRelease(of: key, in: self, release) }
}

@MainActor
enum PaneHoldReleaseBridge {
    static func holdsRelease(of key: String, in pane: PaneController, _ release: @escaping @MainActor () -> Void) -> Bool {
        pane.holdReleases.holdsRelease(of: key, paintHold: pane.view.paintHold, displayedContent: pane.view.content, currentTabKey: pane.currentTabKey, selectedTabKey: pane.stripModel.selectedID?.rawValue, afterClosing: { pane.workspace?.layoutView.afterClosing(pane.layoutPaneID, id: key, release) == true }, isHeldByPaintHold: { isHeldByPaintHold(key: key, kept: $0, in: pane) }, release)
    }
    static func isHeldByPaintHold(key: String, kept: NSView, in pane: PaneController) -> Bool {
        (kept === pane.view.browserChrome.chrome && pane.services.cache.browsers[key].map { pane.view.browserChrome.chrome?.shows($0.state) == true } == true) || pane.existingContent(for: key)?.view === kept || pane.services.pages.existingView(key) === kept || pane.services.agentTabs.existingView(key, machine: pane.daemon.machineID) === kept
    }
    static func drainPendingReleases(for key: String, in pane: PaneController) {
        pane.holdReleases.drainPending(for: key, paintHold: pane.view.paintHold) { isHeldByPaintHold(key: key, kept: $0, in: pane) }
    }
    static func showAwaitingBrowserChrome(in pane: PaneController) {
        let chrome = pane.view.browserChrome.chrome ?? { let c = pane.view.browserChrome.bind(DeferredBrowserTab(id: .random(), engine: .webkit, url: nil, title: nil), state: BrowserChromeTabState()); c.deferRelease = { [weak c] in c?.deferredPastPaintHold($0) ?? false }; return c }()
        chrome.awaitNewTab(); if pane.view.content !== chrome { _ = pane.view.show(chrome) }
    }
    static func keepHeldBrowserVisible(in pane: PaneController, shownBefore: String?, nextKey: String?, keptOutgoing: Bool) {
        guard let shownBefore, shownBefore != nextKey, !pane.services.cache.owedHides.owes(shownBefore), let browser = pane.services.cache.browsers[shownBefore], pane.view.browserChrome.chrome?.shows(browser.state) == true else { return }
        if let kept = pane.view.paintHold.kept, kept === pane.view.browserChrome.chrome {
            BrowserPaintHoldSupport.keepVisibleDuringHold(tab: browser.tab, kept: kept, afterHold: { pane.view.paintHold.afterHold(of: $0, $1) }, isStillShown: { [weak cache = pane.services.cache] in cache?.shownPages.contains(shownBefore) == true })
        } else if keptOutgoing, pane.view.content === pane.view.browserChrome.chrome {
            BrowserPaintHoldSupport.keepVisibleDuringPendingBrowser(tab: browser.tab, deferHide: { pane.holdReleases.deferRelease(for: shownBefore, $0) }, isStillShown: { [weak cache = pane.services.cache] in cache?.shownPages.contains(shownBefore) == true })
        }
    }
}

@MainActor
private func beginDeferredPaneClose(for controller: PaneController, in workspace: WorkspaceContentController, sizedByDaemon: Bool) -> PendingPaneClose? {
    // The held topology, what this turn queued built while this pane still shows (else it lacks the pane and its moved tabs).
    let held = workspace.focus.currentState().topology
    let wasZoomed = workspace.layoutModel.screens.contains { $0.zoomed && $0.contains(controller.layoutPaneID) }
    let focused = controller.isFocusedInWorkspace
    let generation = workspace.focus.state.generation
    let outer = workspace.layoutModel.closeFocus.beginDefer()
    let close = workspace.layoutModel.showPaneClose(controller.layoutPaneID, sizedByDaemon: sizedByDaemon)
    workspace.layoutModel.closeFocus.endDefer(outer)
    guard let close else { return nil }
    if focused { workspace.layoutModel.closeFocus.rememberClosed(close, generation: generation) }
    let store = controller.daemon.store, paneKey = controller.paneKey, paneModel = controller.pane
    if wasZoomed {
        workspace.focus.send(.topology(workspace.focusTopology()))
    } else if held.contains(pane: paneKey) {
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
