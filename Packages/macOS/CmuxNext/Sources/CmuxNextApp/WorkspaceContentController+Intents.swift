import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout

// Layout intents -> daemon commands; ended gestures send one command whose daemon transaction settles or rejects it.
extension WorkspaceContentController {
    func handle(_ intent: LayoutIntent) {
        switch intent {
        case .focus(let pane):
            services.actionJournal.recordUIEvent(
                kind: .focus,
                targetKind: "pane",
                actionID: "layout.focusPane",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                paneID: pane.rawValue,
                windowID: state.id
            )
            // Mouse-down in a pane or layout keyboard navigation. A press in a workspace shown beside the focused one
            // (`sidebar.multiView`) focuses it first: a parked content's pane is not in the window's topology.
            if isParked, state.isOnScreenBeside(workspace.id) { services.windows.show(workspaceID: workspace.id, in: state) }
            focus.send(.focusPane(pane.rawValue, source: .intent))
        case .setSplitRatio, .setColumnWidth, .setLayoutSizes:
            // A gesture's ended sizes: one command, or one `set-layout-sizes` batch when supported.
            guard let sizes = intent.sizes else { return }
            if handles.sizeValues(sizes.values) == nil { applyLayoutIfChanged() }
            guard let wire = handles.gestureSizeValues(sizes.values, noticeOn: daemon) else { return layoutModel.rejectTransaction(sizes.transaction) }
            let isAutomatedSizing = LayoutSizingBatch.isEmitting(in: layoutModel)
            if !isAutomatedSizing {
                services.actionJournal.recordUIEvent(
                    kind: .move,
                    targetKind: "pane",
                    actionID: "layout.resize",
                    workspaceID: workspace.id,
                    workspaceKey: workspace.key?.rawValue,
                    windowID: state.id
                )
            }
            let expectedRevision = isAutomatedSizing ? LayoutSizingCoordinator.layoutRevision(for: sizes.values, in: layoutModel, screens: handles.screens, workspace: workspace) : nil
            let commands = LayoutSizeCommands(wire, transaction: gestureTransactions.number(for: sizes.transaction), batch: daemon.supports(DaemonCapability.layoutSizesBatch.rawValue), expectedLayoutRevision: expectedRevision)
            sendGesture(sizes.transaction, label: commands.label, layoutSizing: isAutomatedSizing, sizeWrite: true) { try await commands.send(on: $0) }
        case .setColumnDock(_, let anyPane, let dock, let transaction):
            services.actionJournal.recordUIEvent(
                kind: dock != nil ? .pin : .unpin,
                targetKind: "pane",
                actionID: dock != nil ? "layout.dockColumn" : "layout.undockColumn",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                paneID: anyPane.rawValue,
                windowID: state.id
            )
            // Hidden until the daemon serves it; a stale intent rolls back.
            guard daemon.supports(DaemonCapability.dockColumns.rawValue), let handle = handles.panes[anyPane] else {
                return layoutModel.rejectTransaction(transaction)
            }
            // A top or bottom dock needs edge-docks-v1; roll back otherwise.
            if dock?.edge.isBand == true, !daemon.supports(DaemonCapability.edgeDocks.rawValue) {
                return layoutModel.rejectTransaction(transaction)
            }
            let daemonTransaction = gestureTransactions.number(for: transaction)
            let wire = dock.map(LayoutMapping.snapshot)
            sendGesture(transaction, label: "set-column-dock") { connection in
                try await connection.setColumnDock(of: handle, dock: wire, transaction: daemonTransaction)
            }
        case .setRowHeights(let column, let heights, let fit):
            setRowHeights(column, heights: heights, fit: fit)
        case .newRow(let below, let height):
            services.actionJournal.recordUIEvent(
                kind: .split,
                targetKind: "pane",
                actionID: "layout.newRow",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                paneID: below.rawValue,
                windowID: state.id
            )
            guard daemon.supports(DaemonCapability.rows.rawValue), let handle = handles.panes[below] else {
                return services.registry.refuse(daemon.missingCapabilityMessage(DaemonCapability.rows.rawValue))
            }
            let options = SpawnOptions(cwd: panes[below]?.selectedTab?.cwd, size: workspaceProjectedNewRowTerminalSize(self, below: below, height: height), workspace: workspace.key)
            let command = NewRowCommand(pane: handle, height: height, options: options)
            guard command.isOptimistic(on: daemon) else {
                let store = daemon.store
                spawnPane("new-row") { try await RowCommands($0).newRow(below: try await store.daemonTarget(handle), height: height, options: options) }
                return
            }
            let provisional = ProvisionalPane(rowHeight: height)
            createInKeysTurn("newRow", provisional: provisional) { command.intendNow(on: self.daemon, provisional: provisional) }
        case .selectScreen(let screen):
            services.actionJournal.recordUIEvent(
                kind: .focus,
                targetKind: "screen",
                actionID: "layout.selectScreen",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                windowID: state.id
            )
            // Every screen switch (switcher click, screen actions) focuses the
            // screen's most recently focused pane (its active
            // pane), through the coordinator so history and the window's
            // remembered focus move too.
            focusRememberedPane(on: screen)
            services.windows.recordSaver.stateDidChange(state)
        case .scrollTo:
            services.windows.recordSaver.stateDidChange(state)
        case .cancelGesture:
            // No `.ended` will come for this gesture (its target went away); nothing of it was sent.
            return
        case .setFloatingFrame(let pane, _), .raiseFloatingPane(let pane):
            services.actionJournal.recordUIEvent(
                kind: .focus,
                targetKind: "pane",
                actionID: "layout.floatingPane",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                paneID: pane.rawValue,
                windowID: state.id
            )
            if let handle = handles.panes[pane] { daemon.bringFloatingPaneToFront(handle, frame: intent.floatingFrame) }
        case .dropTab(let tabID, let target):
            services.actionJournal.recordUIEvent(
                kind: .move,
                targetKind: "tab",
                actionID: "layout.dropTab",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                tabID: tabID.rawValue,
                windowID: state.id
            )
            drop(tabID, on: target)
        case .newColumn(let after, _):
            services.actionJournal.recordUIEvent(
                kind: .split,
                targetKind: "pane",
                actionID: "layout.newColumn",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                paneID: after.rawValue,
                windowID: state.id
            )
            newColumn(after: after, options: SpawnOptions(cwd: panes[after]?.selectedTab?.cwd, size: workspaceProjectedNewColumnTerminalSize(self, after: after), workspace: workspace.key))
        case .newColumnLeft(let pane, _):
            services.actionJournal.recordUIEvent(
                kind: .split,
                targetKind: "pane",
                actionID: "layout.newColumnLeft",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                paneID: pane.rawValue,
                windowID: state.id
            )
            newColumn(after: pane, left: true, options: SpawnOptions(cwd: panes[pane]?.selectedTab?.cwd, size: workspaceProjectedNewColumnTerminalSize(self, after: pane, left: true), workspace: workspace.key))
        case .split(let pane, let axis):
            services.actionJournal.recordUIEvent(
                kind: .split,
                targetKind: "pane",
                actionID: axis == .horizontal ? "layout.splitRight" : "layout.splitDown",
                workspaceID: workspace.id,
                workspaceKey: workspace.key?.rawValue,
                paneID: pane.rawValue,
                windowID: state.id
            )
            guard let handle = handles.panes[pane], let model = daemon.store.pane(handle) else { return }
            let cwd = panes[pane]?.selectedTab?.cwd
            let direction: SplitDirection = axis == .horizontal ? .right : .down
            let key = workspace.key
            let splitSize = workspaceProjectedSplitTerminalSize(self, splitting: pane, axis: axis)
            // A split stays in its column: never a new column, never a scroll.
            switch services.splitRoom(for: model, edge: axis == .horizontal ? .right : .bottom) {
            case .split:
                let (policy, legacy) = LayoutSizingCoordinator.atomicSplitPlan(pane: pane, axis: axis, daemon: daemon, layoutModel: layoutModel)
                let store = daemon.store, options = SpawnOptions(cwd: cwd, size: splitSize, workspace: key, sizing: policy)
                let applyLegacy: (@MainActor () -> Void)? = if legacy.isEmpty {
                    nil
                } else {
                    { @MainActor [layoutModel] in layoutModel.applySplitSizing(legacy) }
                }
                spawnPane("split", then: applyLegacy) { try await $0.split(try await store.daemonTarget(handle), direction: direction, options: options) }
            case .newColumn:
                services.registry.refuse(RefusalStrings.columnTooNarrowToSplit)
            case .refused(let reason):
                services.registry.refuse(reason)
            }
        }
    }

    /// A new terminal column right of `after` (left with `left`), its shell spawned with `options`
    /// (New Column, and a person's new terminal from Home's pinned dock alone,
    /// `ChatColumnPlacement.openBesideDock`). No column there resizes (R3b).
    ///
    /// On a daemon with client keys the column shows, focused, in this turn (instant-new-surfaces):
    /// a provisional pane in a provisional column, laid out and mounted before the key's frame; the
    /// daemon's pane takes it over under the same public id. Otherwise it waits for the reply.
    func newColumn(after: LayoutPaneID, left: Bool = false, options: SpawnOptions) {
        guard let handle = handles.panes[after] else { return }
        let width = layoutModel.newColumnWidth(nextTo: after)
        let command = NewColumnCommand(pane: handle, width: width, left: left, options: options)
        // The action refuses New Column Left first (ColumnHandlers); a script's intent stops here.
        guard command.isSupported(on: daemon) else { return }
        guard command.isOptimistic(on: daemon) else {
            let store = daemon.store
            spawnPane("new-pane-right") { connection in
                try await connection.newColumn(beside: try await store.daemonTarget(handle), left: left, width: width, options: options)
            }
            return
        }
        let provisional = ProvisionalPane(columnWidth: width, left: left)
        createInKeysTurn("newColumn", provisional: provisional) {
            command.intendNow(on: self.daemon, provisional: provisional)
        }
    }

    /// One optimistic pane create (New Column, New Row) in the key's turn: focus expects the
    /// provisional tab, typed keys wait for it (`CreationInputCoordinator`), the intent puts it in
    /// the store, and `applyCurrent` lays it out and mounts it before the key's frame.
    private func createInKeysTurn(_ label: String, provisional: ProvisionalPane,
                                  _ intend: () -> @MainActor () async throws -> SurfaceCreated) {
        let intent = beginFocusIntent()
        focus.expect(.tab(provisional.tabID), generation: intent)
        let window = layoutView.window
        let keyRouter = services.keyRouter
        let keys = keyRouter.creationInputCoordinator.begin(in: window, generation: intent,
                                                            earlyTab: daemon.queuesCreatingInput ? provisional.tabID : nil,
                                                            tab: provisional.tabID)
        let send = BenchSpans.measure("\(label).intend") { intend() }
        BenchSpans.measure("\(label).layout") { applyCurrent() }
        let logger = daemon.logger
        // [services, state]: the task pins this controller's owners until it ends (cx-6so P1b).
        // After the create before it (a fast second press may target its stand-in).
        let previous = pendingCreate
        let work: ActionWork = Task { [services, state] in
            var landed = false
            defer { keyRouter.creationInputCoordinator.resolve(keys, landed: landed, in: window) }
            _ = await previous?.value
            defer { withExtendedLifetime((services, state)) {} }
            do {
                _ = try await send()
                BenchSpans.mark("\(label).reply.optimistic")
                landed = true
                return nil
            } catch is PaneSplitCancelled {
                return nil // the person closed the new pane first
            } catch {
                logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                return .create(label, error)
            }
        }
        pendingCreate = work
        // A refusal never vanishes: the stand-in rolls back and the refusal shows where refusals show (rule a).
        services.registry.trackRollingBack(ActionID(rawValue: label), work)
    }

    /// Runs a pane-creating command and focuses the new pane when it lands;
    /// `then` runs after it succeeded (a split's sizing).
    private func spawnPane(_ label: String, then: (@MainActor () -> Void)? = nil,
                           _ body: @escaping @Sendable (isolated DaemonConnection) async throws -> SurfaceCreated) {
        guard let connection = daemon.connection else { return }
        let intent = beginFocusIntent()
        // [services, state]: the task pins this controller's owners until it ends (cx-6so P1b).
        Task { [services, state] in
            do {
                expectFocus(on: try await body(connection).surface, generation: intent)
                then?()
            } catch {
                daemon.logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
            withExtendedLifetime((services, state)) {}
        }
    }

    /// A row divider release: one typed intent in the store's log, shown
    /// over the mirror until the daemon settles or refuses it (rows.md Z1;
    /// the layout model keeps no copy).
    private func setRowHeights(_ column: LayoutColumnID, heights: [RowHeight], fit: Bool) {
        guard daemon.supports(DaemonCapability.rows.rawValue), let handle = handles.columns[column] else { return }
        var mapped: [RowHeightValue] = []
        for height in heights {
            guard let row = handles.rows[height.row] else { return }
            mapped.append(RowHeightValue(row: row, height: height.height))
        }
        LayoutSizingCoordinator.sendRowHeights(column: column, handle: handle, values: mapped, fit: fit, expectedRevision: nil, daemon: daemon) { [weak self] in
            if let view = self?.layoutView { RowDragPreviewCleanup.clear(column: column, in: view) }
        }
    }

    private func sendGesture(_ transaction: LayoutTransactionID, label: String, layoutSizing: Bool = false, sizeWrite: Bool = false,
                             _ body: @escaping DaemonCommandBody) {
        let coordinator = layoutSizing ? services.machines.reopenCoordinator : nil
        if coordinator?.isReopeningTabs(machineID: daemon.machineID) == true {
            gestureTransactions.answered(transaction); return layoutModel.rejectTransaction(transaction)
        }
        coordinator?.beginCloseSizing(machineID: daemon.machineID)
        Task { [weak self, daemon, layoutModel] in
            defer { coordinator?.endCloseSizing(machineID: daemon.machineID) }
            let ok = sizeWrite ? await LayoutSizeWrite.run(label, on: daemon, body) : await daemon.run(label, body)
            self?.gestureTransactions.answered(transaction)
            ok ? layoutModel.settleTransaction(transaction) : layoutModel.rejectTransaction(transaction)
        }
    }

    // MARK: Tab drops onto the layout

    func drop(_ tabID: LayoutTabID, on target: LayoutDropTarget) {
        guard let (tab, source) = services.locateTab(tabID.rawValue, onMachine: daemon.machineID) else { return }
        focus.send(.dragEnded(.dropped(tabs: [tab.id], awayFrom: source.id)))
        let restore: @MainActor (Bool) -> Void = { [services] ok in if !ok { services.restoreDetachedTab(tabID.rawValue) } }
        switch target {
        case .pane(let pane, let zone):
            guard let handle = handles.panes[pane], let paneModel = daemon.store.pane(handle) else { return }
            switch zone {
            case .center:
                TabMoves.move(tab, to: paneModel, index: paneModel.tabs.count, services: services, completion: restore)
            case .left: TabMoves.toNewSplit(tab, pane: paneModel, edge: .left, services: services, completion: restore)
            case .right: TabMoves.toNewSplit(tab, pane: paneModel, edge: .right, services: services, completion: restore)
            case .top: TabMoves.toNewSplit(tab, pane: paneModel, edge: .top, services: services, completion: restore)
            case .bottom: TabMoves.toNewSplit(tab, pane: paneModel, edge: .bottom, services: services, completion: restore)
            }
        case .newColumn(let screen, let after):
            let column = after.flatMap { id in layoutModel.screens.first { $0.id == screen }?.layout.columns.first { $0.id == id } }
                ?? layoutModel.screens.first { $0.id == screen }?.layout.columns.last { $0.dock == nil }
            guard let anchor = column?.root.panes.last, let handle = handles.panes[anchor],
                  let paneModel = daemon.store.pane(handle) else { return }
            TabMoves.toNewColumn(tab, anchor: paneModel, afterColumn: column.flatMap { handles.columns[$0.id] }, services: services, completion: restore)
        case .newDock(let screen, let edge):
            // The anchor names the screen only; the daemon places the band.
            guard let anchor = layoutModel.screens.first(where: { $0.id == screen })?.layout.panes.first,
                  let handle = handles.panes[anchor], let paneModel = daemon.store.pane(handle) else { return restore(false) }
            TabMoves.toNewDockColumn(tab, anchor: paneModel, edge: edge, services: services, completion: restore)
        }
    }
}

extension WorkspaceContentController: DividerWorkspace {
    var dividerFocusedPane: LayoutPaneID? { focusedPane?.layoutPaneID }
    func openAtDivider(_ kind: DividerInsertKind, from id: LayoutPaneID, horizontal: Bool, insertion: DividerInsertion, origin: ActionOrigin) -> String? {
        guard let pane = panes[id] else { return RefusalStrings.noDivider }
        switch kind {
        case .terminal:
            let aimed = ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.paneKey), origin: origin).onMachine(daemon.machineID)
            PaneHandlers.split(AppActionContext(services: pane.services), aimed, direction: horizontal ? .right : .down, insertion: insertion)
        case .browser:
            guard PaneBrowserTabOpener(controller: pane).opensInSplit else { return RefusalStrings.dividerBrowser }
            // A tab the CLI, MCP or a script opens is an agent's, as TabLifecycle.newBrowser marks it (plans/cmux-next/browser.md).
            let agentDriven = [.cli, .mcp, .script].contains(origin)
            pane.newBrowserTab(split: BrowserTabSplitRequest(direction: horizontal ? .right : .down, insertion: insertion,
                                                             agentDriven: agentDriven) { _ in })
        case .newTabPage: NewTabPage.split(pane, edge: horizontal ? .right : .bottom, insertion: insertion)
        case .agentChat: // the sizing shows with its pane, goes with a refusal (as a New Tab page split's)
            let sizing = layoutModel.showSplitSizing(insertion.sizing), model = layoutModel
            let started = pane.services.agentTabs.openTab(in: pane, split: horizontal ? .right : .down, around: insertion.around) { _ in model.commitSplitSizing(sizing) } failed: { model.cancelSplitSizing(sizing) }
            if started { applyCurrent() } else { model.cancelSplitSizing(sizing) }
        }
        return nil
    }
}
