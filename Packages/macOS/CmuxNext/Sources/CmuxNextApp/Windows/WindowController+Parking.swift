import AppKit
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextHibernation
import CmuxNextLayout

// Parked workspaces (plans/cmux-next/tab-lifecycle.md): the workspaces this window showed most recently stay
// mounted and paused (`ParkedWorkspaceBudget`), so a switch back swaps its view in within the frame.
extension WindowController {
    /// The shown workspace, then the parked ones from the most recently shown, each with its theme scope.
    var mountedContents: [WorkspaceContentController] {
        (content.map { [$0] } ?? []) + parked.values.sorted { $0.parkedSerial > $1.parkedSerial }
    }

    /// The tabs workspace `id` shows when the person selects it in this window (hover preload,
    /// plans/cmux-next/hover-preload-DESIGN.md): the selected tab of each pane on its active screen
    /// (the zoomed pane alone when one is zoomed), this window's selection when it is parked here, else
    /// the daemon's default tab. None for the workspace this window shows.
    func shownTabsIfSelected(_ id: String) -> [String] {
        guard id != state.workspaceID else { return [] }
        let kept = parked[id]
        guard let workspace = kept?.workspace ?? services.machines.workspace(id: id)?.0,
              let screen = workspace.screens.first(where: \.isActive) ?? workspace.screens.first else { return [] }
        var chosen: [String: String] = [:]
        if let kept { for pane in kept.panes.values { if let key = pane.currentTabKey { chosen[pane.paneKey] = key } } }
        let panes = screen.panes.map { pane in
            // The parked pane's tab, else this window's remembered tab of the pane, else the daemon's default:
            // the order a show resolves it in.
            let remembered = state.selection.selection(in: pane.id).flatMap { tab in pane.tabs.contains { $0.id == tab } ? tab : nil }
            let fallback = pane.tabs.indices.contains(pane.defaultTabIndex) ? pane.tabs[pane.defaultTabIndex].id : pane.tabs.first?.id
            return HoverWakePanes.Pane(id: pane.id, selected: chosen[pane.id] ?? remembered ?? fallback)
        }
        let zoomed = screen.zoomedPane.flatMap { handle in screen.panes.first { $0.handle == handle }?.id }
        return HoverWakePanes(panes, zoomed: zoomed).shownTabs()
    }

    /// The window's half of the warm-up (plans/cmux-next/workspace-prewarm-DESIGN.md): a premounted view is built as the
    /// next Cmd-N's is, parked off screen; its shown tabs' content is made hidden; terminals attach ahead hidden.
    var prewarmHooks: WorkspacePrewarmer<WorkspaceContentController>.Hooks {
        .init(shown: { [weak self] in self?.state.workspaceID }, parked: { [weak self] in self?.parked[$0] },
              order: { [weak self] in self?.sidebar.container.sidebarView.workspaceListOrder.map(\.rawValue) ?? [] },
              budget: { [weak self] in WorkspacePrewarmBudget(pressure: self?.services.memoryPressure.levelForWarming() ?? .normal, lowPower: LowPowerMode.system.isEnabled, physicalBytes: ProcessInfo.processInfo.physicalMemory) }, // the app's level, read again while not normal
              build: { [weak self] id in
                  guard let self, let (workspace, daemon) = services.machines.workspace(id: id) else { return nil }
                  let view = WorkspaceContentController(workspace: workspace, daemon: daemon, services: services, state: state, parked: true, parentThemeScope: themeScope)
                  view.park(serial: 0) // its panes draw nothing until shown (`unpark` at the show)
                  view.contentView.setParked(true)
                  root.contentHost.addPrewarmedSubview(view.contentView) // laid out at the window's size: the show only swaps it in
                  return view
              },
              teardown: { $0.teardown() }, isWaiting: { [weak self] view in view.isParked && self?.content !== view },
              warmSteps: { view, limit in // the panes in its viewport first; each step makes one shown tab's content
                  let visible = view.layoutModel.visiblePanes.compactMap { view.panes[$0] }
                  return (visible.isEmpty ? Array(view.panes.values) : visible).sorted { $0.paneKey < $1.paneKey }.prefix(limit).compactMap { pane in
                      pane.stripModel.selectedID.map { id -> @MainActor () -> Void in { [weak pane] in _ = pane?.warmAhead(id.rawValue) } }
                  }
              },
              attachWorkspace: { [weak self] id, limit in self.flatMap { window in window.services.machines.workspace(id: id).map { window.attachAhead(window.shownTabsIfSelected(id), of: $0.0.screens.flatMap(\.panes), on: $0.1, limit: limit) } } ?? [] },
              attachScreen: { [weak self] screen, limit in
                  guard let self, let content, let model = content.workspace.screens.first(where: { $0.id == screen }), !model.isActive else { return [] }
                  let shown = model.panes.compactMap { pane in state.selection.selection(in: pane.id) ?? (pane.tabs.indices.contains(pane.defaultTabIndex) ? pane.tabs[pane.defaultTabIndex].id : pane.tabs.first?.id) }
                  return attachAhead(shown, of: model.panes, on: content.daemon, limit: limit)
              },
              dropAttach: { [weak self] key in self?.services.cache.attachAhead.drop(key) })
    }

    /// Starts hidden attachments of the terminal tabs `keys` of `panes` (no surface), at most `limit`; the keys started.
    private func attachAhead(_ keys: [String], of panes: [PaneModel], on daemon: DaemonService, limit: Int) -> [String] {
        let tabs = panes.flatMap(\.tabs)
        return Array(keys.filter { key in tabs.first { $0.id == key }.map { services.cache.attachAhead($0, daemon: daemon, visible: false) } ?? false }.prefix(limit))
    }

    /// Whether premounted `view` still shows `workspace` on `daemon` as this window would build it (guest or own).
    func prewarmFits(_ view: WorkspaceContentController, _ workspace: WorkspaceModel, _ daemon: DaemonService) -> Bool {
        view.workspace === workspace && view.daemon === daemon && view.isGuestView == services.windows.registry.value.isGuest(workspace.id, in: state.id)
    }

    /// Critical memory pressure: the parked workspaces leave (views, panes, observations; their
    /// terminal surfaces already left the warm set) and mount again when shown, with their
    /// view-only state (strip and screen bar scroll) reset. The one under a top page stays: it is
    /// this window's workspace. So do the ones on screen beside the shown one (`sidebar.multiView`).
    func releaseParked() {
        for (id, controller) in parked where !keepsParked(id) {
            parked[id] = nil
            controller.teardown()
        }
    }

    /// Workspace `id` hibernated (plans/cmux-next/workspace-hibernation-DESIGN.md): its parked content
    /// leaves (views, panes, observations) and mounts again, cold, when shown. Never the shown
    /// workspace, the one under a top page or one on screen beside it.
    func releaseParked(_ id: String) {
        guard id != state.workspaceID, !isOnScreenBeside(id), let controller = parked.removeValue(forKey: id) else { return }
        controller.teardown()
    }

    /// On screen beside the shown workspace: in the `sidebar.multiView` set, a shown docked workspace or the stage's
    /// workspace while a dock has the focus (`window.dockedWorkspaces`).
    func isOnScreenBeside(_ id: String) -> Bool {
        state.isOnScreenBeside(id)
    }

    /// Whether a pane of a workspace that this window shows (its content, or a parked one on screen beside it) has tab `id` selected in its strip, drawn yet or not. `pane` does not count (the pane that leaves the tab now).
    func showsSelected(_ id: String, besides pane: PaneController? = nil) -> Bool { (parked.values.filter { isOnScreenBeside($0.workspace.id) } + [content].compactMap { $0 }.filter { !$0.isParked }).contains { $0.panes.values.contains { $0 !== pane && $0.stripModel.selectedID?.rawValue == id } } }

    /// Whether this window draws tab `id` of `pane` now: no top page, the pane in the viewport of the shown workspace's
    /// active screen (`visiblePanes`), and `id` the tab its strip shows. Never a remembered selection, which outlives
    /// a screen switch, a page or a scroll.
    func showsOnScreen(_ id: String, in pane: PaneModel) -> Bool {
        guard state.page == nil, let content else { return false }
        return content.layoutModel.visiblePanes.contains { content.panes[$0].map { $0.pane === pane && $0.stripModel.selectedID?.rawValue == id } == true }
    }

    /// Parks `controller`; past the budget the oldest leave, never `controller` itself (a page may cover it).
    /// `leaving` is the workspace about to show: `show` takes it out next, so it neither counts nor leaves.
    func park(_ controller: WorkspaceContentController, leaving: String? = nil) {
        parkSerial &+= 1
        controller.park(serial: parkSerial)
        parked[controller.workspace.id] = controller
        // Past `ParkedWorkspaceBudget.standard`'s capacity the least recently parked leave, as under critical pressure.
        for id in ParkedWorkspaceBudget.standard.evictions(parked: parked.mapValues(\.parkedSerial), parkedNow: controller.workspace.id, leaving: leaving, keeps: keepsParked) {
            parked.removeValue(forKey: id)?.teardown()
        }
    }

    /// The one under a top page (this window's workspace) and the ones on screen beside the shown one (multi-view, docks).
    private func keepsParked(_ id: String) -> Bool {
        (content == nil && id == state.workspaceID) || isOnScreenBeside(id)
    }
}
