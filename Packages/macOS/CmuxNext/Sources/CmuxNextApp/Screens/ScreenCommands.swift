import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextTabs

/// The one mutation path for screens: the screen bar, the palette, context
/// menus, shortcuts, and the CLI all call these (cmux-shared-behavior).
/// Every change is one daemon command; name, color, icon and pin show first
/// as store intents, the rest when the store echo updates the bar and the layout.
@MainActor
enum ScreenCommands {
    // MARK: Selection

    /// Shows `screen` in `content`; the layout's screen intent focuses the
    /// screen's most recently focused pane
    /// (`WorkspaceContentController.focusRememberedPane`).
    static func select(_ id: LayoutScreenID, in content: WorkspaceContentController) {
        content.layoutModel.selectScreen(id)
    }

    /// Selects the neighbor `offset` screens away, wrapping.
    static func selectAdjacent(_ offset: Int, in content: WorkspaceContentController) {
        let screens = content.layoutModel.screens
        guard screens.count > 1 else { return }
        let index = screens.firstIndex { $0.id == content.layoutModel.activeScreenID } ?? 0
        select(screens[((index + offset) % screens.count + screens.count) % screens.count].id, in: content)
    }

    // MARK: Create and close

    /// New screen in `workspace`, selected and focused when it lands. With a
    /// non-empty `spec` (or `cwd`) on a daemon with `screen-metadata-v1`, the
    /// metadata is applied in the same commit.
    static func create(in workspace: WorkspaceModel, daemon: DaemonService, content: WorkspaceContentController?,
                       spec: ScreenSpec = ScreenSpec(), cwd: String? = nil) {
        create(in: workspace, daemon: daemon, content: content, specs: [(spec, cwd)])
    }

    /// New screens, one request after another in one task, so each spec's index applies in order.
    static func create(in workspace: WorkspaceModel, daemon: DaemonService, content: WorkspaceContentController?, specs: [(ScreenSpec, String?)]) {
        guard let connection = daemon.connection else { return }
        let handle = workspace.handle, key = workspace.key
        let intent = content?.beginFocusIntent()
        let extended = daemon.supports(DaemonCapability.screenMetadata.rawValue)
        let targetSize = content.flatMap { workspaceProjectedNewScreenTerminalSize($0, nextScreenCount: workspace.screens.count + 1) }
        let window = content?.layoutView.window, keyRouter = content?.services.keyRouter
        let keys = keyRouter?.creationInputCoordinator.begin(in: window, generation: intent, earlyTab: nil, tab: nil, machine: daemon.machineID)
        Task {
            var landed = false
            defer { if let keys { keyRouter?.creationInputCoordinator.resolve(keys, landed: landed, in: window) } }
            for (spec, cwd) in specs {
                do {
                    let surface: SurfaceID
                    if extended {
                        surface = try await connection.newScreen(in: handle, spec: spec, options: SpawnOptions(cwd: cwd, size: targetSize, workspace: key)).surface
                    } else {
                        surface = try await connection.newScreen(in: handle, size: targetSize).surface
                    }
                    content?.expectFocus(on: surface, generation: intent)
                    landed = true
                } catch {
                    daemon.logger.error("new-screen failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    /// A copy of `ref`'s screen right after it: same name, color, icon, and
    /// group, with a terminal in the directory of the screen's active tab.
    /// Several (one workspace's): the last first, in order, so no copy shifts a screen still to copy.
    static func duplicate(_ refs: [ScreenRef]) {
        guard let first = refs.first else { return }
        let specs = refs.reversed().map { ref -> (ScreenSpec, String?) in
            let screen = ref.screen, pane = screen.defaultPane.flatMap(screen.pane) ?? screen.panes.first
            let cwd = pane.flatMap { $0.tabs.indices.contains($0.defaultTabIndex) ? $0.tabs[$0.defaultTabIndex] : $0.tabs.first }?.cwd
            return (ScreenSpec(name: screen.name, color: screen.color, icon: screen.icon, index: ref.index + 1, group: screen.group), cwd)
        }
        create(in: first.workspace, daemon: first.daemon, content: first.content, specs: specs)
    }

    /// Closes screens. Their terminals detach and are reaped after the grace
    /// period. Several screens (Close Other Screens, to the Right, to the Left)
    /// close in one `layout.bulk` request (`BulkClosePlan`): one closed group,
    /// so one Reopen Closed brings every one of them back.
    static func close(_ screens: [ScreenModel], in workspace: WorkspaceModel, daemon: DaemonService, services: AppServices) {
        services.keyRouter.creationInputCoordinator.drop(closing: screens.flatMap(\.panes)) // a pane of them still starting takes its keys with it
        let plan = BulkClosePlan(screens, servesBulk: daemon.servesBulkClose, id: \.resourceID,
                                 hasTabs: { $0.panes.contains { !$0.tabs.isEmpty } })
        if !plan.bulk.isEmpty {
            let ids = plan.bulk.map(\.id)
            services.registry.track(services.machines.reopenCoordinator.runTrackedClose(on: daemon, label: "close-screens") { try await $0.state.closeBulk(.screen, ids: ids) })
        }
        for screen in plan.each {
            let handle = screen.handle
            services.registry.track(services.machines.reopenCoordinator.runTrackedClose(on: daemon, label: "close-screen") { try await $0.closeScreen(handle) })
        }
    }

    // MARK: Metadata

    // Name, color, icon and pin are store intents: the bar, the sidebar and every menu show the
    // change in the input's turn, the reply settles it, a refusal puts it back and the registry
    // says why (zero-latency.md, the budget contract). The caller settles the effect: an action
    // handler returns it, a direct gesture hands it to `ActionRegistry.settle`.

    static func rename(_ screen: ScreenModel, to name: String, daemon: DaemonService) -> ActionEffect {
        let handle = screen.handle
        return daemon.intentEffect("rename-screen", .renameScreen(screen: handle, name: name)) { try await $0.renameScreen(handle, to: name) }
    }

    /// The screen's public id when its daemon takes `screen.update` and
    /// `screen.move` (state resources); nil keeps the raw commands.
    static func stateID(_ screen: ScreenModel, _ daemon: DaemonService) -> ResourceID? {
        daemon.store.servesStateResources ? screen.resourceID : nil
    }

    static func setColor(_ screen: ScreenModel, _ color: String?, daemon: DaemonService) -> ActionEffect {
        let handle = screen.handle, resource = stateID(screen, daemon), update = color.map(FieldUpdate.set) ?? .clear
        return daemon.intentEffect("set-screen-metadata", .setScreenColor(screen: handle, color: color)) {
            if let resource { return try await $0.state.updateScreen(resource, color: update) }
            _ = try await $0.setScreenMetadata(handle, color: update)
        }
    }

    static func setIcon(_ screen: ScreenModel, _ icon: String?, daemon: DaemonService) -> ActionEffect {
        let handle = screen.handle, resource = stateID(screen, daemon), update = icon.map(FieldUpdate.set) ?? .clear
        return daemon.intentEffect("set-screen-metadata", .setScreenIcon(screen: handle, icon: icon)) {
            if let resource { return try await $0.state.updateScreen(resource, icon: update) }
            _ = try await $0.setScreenMetadata(handle, icon: update)
        }
    }

    static func setPinned(_ screen: ScreenModel, _ pinned: Bool, daemon: DaemonService) -> ActionEffect {
        let handle = screen.handle, resource = stateID(screen, daemon)
        return daemon.intentEffect("set-screen-pinned", .setScreenPinned(screen: handle, pinned: pinned)) {
            if let resource { return try await $0.state.updateScreen(resource, pinned: pinned) }
            _ = try await $0.setScreenPinned(handle, pinned)
        }
    }

    // MARK: Order and moves

    /// Moves `screen` to `index` in its workspace (the daemon keeps pinned
    /// screens first and groups contiguous).
    static func move(_ screen: ScreenModel, to index: Int, daemon: DaemonService) {
        let handle = screen.handle, resource = stateID(screen, daemon)
        daemon.send("move-screen") {
            if let resource { return try await $0.state.moveScreen(resource, to: index) }
            _ = try await $0.moveScreen(handle, to: index)
        }
    }

    /// Moves `screens` (one workspace's) to the end of `target`, in order, in one request task.
    static func move(_ screens: [ScreenModel], toWorkspace target: WorkspaceModel, daemon: DaemonService, services: AppServices) {
        guard let screen = screens.first else { return }
        let source = daemon.store.workspaces.first { $0.screens.contains { $0 === screen } }?.id
        guard !services.windows.crossesIncognito(from: source, to: target.id) else {
            return services.registry.refuse(RefusalStrings.incognitoMismatch)
        }
        let handles = screens.map(\.handle), workspace = target.handle, logger = daemon.logger
        daemon.send("move-screen") { connection in
            for handle in handles { // one that fails stays; the rest still move, as moveToNewWorkspace
                do { _ = try await connection.moveScreen(handle, to: nil, workspace: workspace) } catch {
                    logger.error("move-screen to workspace failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    /// Moves `screens` (one workspace's, in order) into one new workspace, shown in this window (a new
    /// window when `newWindow`): the first makes the workspace, the rest follow it in order, as Move
    /// Tabs to New Workspace takes every selected tab.
    static func moveToNewWorkspace(_ screens: [ScreenModel], daemon: DaemonService, services: AppServices, newWindow: Bool) {
        guard let connection = daemon.connection, let first = screens.first else { return }
        let handles = screens.map(\.handle)
        let state = services.windows.active?.state
        let origin = services.windows.moveOrigin(of: daemon.store.workspaces.first { $0.screens.contains { $0 === first } }?.id)
        Task {
            do {
                let result = try await connection.moveScreen(handles[0], to: nil, newWorkspace: true)
                for handle in handles.dropFirst() { // in order, at the end; one that fails stays, the rest still move and show
                    do { _ = try await connection.moveScreen(handle, to: nil, workspace: result.workspace) } catch {
                        daemon.logger.error("move-screen to new workspace failed: \(String(describing: error), privacy: .public)")
                    }
                }
                guard let key = result.key?.rawValue else { return }
                services.windows.placeMoved(key, from: origin, preferred: state, newWindow: newWindow)
            } catch {
                daemon.logger.error("move-screen new_workspace failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Moves `workspace`'s screens to `order` (a drop of several selected screens), one `move-screen`
    /// per step of the tab bar's planner (`TabSelectionMove.steps`), in order in one task.
    static func reorder(toward order: [String], in workspace: WorkspaceModel, daemon: DaemonService, onFailure: @escaping @MainActor () -> Void) {
        let moves = TabSelectionMove.steps(from: workspace.screens.map { StripTabID($0.id) }, toward: order.map { StripTabID($0) })
            .compactMap { step in workspace.screens.first { $0.id == step.id.rawValue }.map { ($0.handle, stateID($0, daemon), step.index) } }
        guard !moves.isEmpty else { return onFailure() } // nothing to move: the bar shows the daemon's order again
        daemon.send("move-screens", onFailure: { _ in onFailure() }) { connection in
            for (handle, resource, index) in moves {
                if let resource { try await connection.state.moveScreen(resource, to: index) } else { _ = try await connection.moveScreen(handle, to: index) }
            }
        }
    }
}
