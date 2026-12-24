import AppKit
import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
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
              budget: { [weak self] in .live(pressure: self?.services.memoryPressure.levelForWarming() ?? .normal, lowPower: LowPowerMode.system.isEnabled) }, // the app's level, read again while not normal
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
              workspaceTabs: { [weak self] id in self?.shownTabsIfSelected(id) ?? [] },
              screenTabs: { [weak self] screen in
                  guard let self, let content, let model = content.workspace.screens.first(where: { $0.id == screen }), !model.isActive else { return [] }
                  return model.panes.compactMap { pane in state.selection.selection(in: pane.id) ?? (pane.tabs.indices.contains(pane.defaultTabIndex) ? pane.tabs[pane.defaultTabIndex].id : pane.tabs.first?.id) }
              },
              dropAttach: { [weak self] key in self?.services.cache.attachAhead.drop(key) ?? false },
              attachTab: { [weak self] key in self.flatMap { w in (w.services.machines.local.store.tab(id: key) != nil ? w.services.machines.local : w.services.machines.firstRemote { $0.store.tab(id: key) != nil }).flatMap { d in d.store.tab(id: key).map { w.services.cache.attachAhead($0, daemon: d, visible: false) } } } ?? false })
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

extension WindowController {
    func localReservation() -> WorkspaceSpareSlot<WorkspaceContentController> {
    WorkspaceSpareSlot<WorkspaceContentController>(owner: "WorkspaceSpare", on: services.mainWork, wanted: { [weak self] in
            self.map { $0.services.windows.active === $0 && $0.content != nil && $0.services.daemon.reservesWorkspace && $0.services.windows.deferredWindows.isEmpty && $0.services.memoryPressure.allowsWarming() } ?? false
        }, reserve: { [weak self] in
            self.flatMap { $0.services.agentTabs.reserveWorkspace(on: $0.services.daemon, cwd: WorkspaceSpawn().startFolder(roomFolder: $0.services.machines.local.store.profile($0.state.profileID)?.defaults?.cwd, local: true, daemonDefault: NewTerminalStart.defaultFolder(on: $0.services.daemon)), targetSize: windowSinglePaneContentSize($0)) }
        }, build: { [weak self] model in
            self.map { window in BenchSpans.measure("cmdN.reserved.build.init") { WorkspaceContentController(workspace: model, daemon: window.services.daemon, services: window.services, state: window.state, parked: true, parentThemeScope: window.themeScope) } }
        }, mount: { [weak self] content in
            BenchSpans.measure("cmdN.reserved.build.mount") {
                guard let self else { return }
                content.contentView.setParked(true)
                self.root.contentHost.addPrewarmedSubview(content.contentView)
            }
        }, teardown: { $0.teardown() }, workspace: { $0.workspace }, isReserved: { [weak self] in self?.services.daemon.store.reserves($0) ?? false })
    }

    func takeReservation(_ model: WorkspaceModel, on daemon: DaemonService) -> WorkspaceContentController? {
        if services.machines.studioDaemon === daemon { return deviceContent?.take { prewarmFits($0, model, daemon) } }
        return reservedContent.take { $0.workspace === model }
    }

    func prewarmDevice(_ model: WorkspaceModel, on daemon: DaemonService, tab: TabModel) {
        let entry = services.cache.terminal(for: tab, daemon: daemon,
            initialFrame: focusedPane?.view.bounds, initialScale: window?.backingScaleFactor)
        if deviceContent == nil {
            deviceContent = WorkspaceSpareSlot(owner: "CloudWorkspaceSpare", on: services.mainWork,
                wanted: { [weak self] in
                    guard let self else { return false }
                    return services.windows.active === self && services.canWarmWorkspace
                }, reserve: { [weak model] in model }, build: { [weak self, weak daemon] model in
                    guard let self, let daemon else { return nil }
                    return WorkspaceContentController(workspace: model, daemon: daemon, services: services,
                                                      state: state, parked: true, parentThemeScope: themeScope)
                }, mount: { [weak self, weak entry] controller in
                    guard let self else { return }
                    let view = controller.contentView
                    view.setParked(true)
                    root.contentHost.addPrewarmedSubview(view)
                    view.prepareForReveal(targetRect: view.frame, scale: window?.backingScaleFactor ?? 2)
                    entry?.session.preparePromptFrame()
                }, teardown: { $0.teardown() }, workspace: { $0.workspace },
                isReserved: { [weak self] in self?.services.machines.studio?.preparedModel === $0 })
        }
        deviceContent?.fill()
    }
}

extension AppServices {
    func prepareDeviceWorkspace(_ model: WorkspaceModel) {
        guard let owner = machines.studioDaemon, let active = windows.active,
              let tab = model.screens.first?.panes.first?.tabs.first else { return }
        for other in windows.controllers where other !== active { other.dropDeviceContent() }
        active.prewarmDevice(model, on: owner, tab: tab)
    }

    func releaseDeviceWorkspace(_ model: WorkspaceModel) {
        for controller in windows.controllers { controller.dropDeviceContent() }
    }
}

extension WindowController {
    func dropDeviceContent() {
        deviceContent?.drop()
        deviceContent = nil
    }
}
