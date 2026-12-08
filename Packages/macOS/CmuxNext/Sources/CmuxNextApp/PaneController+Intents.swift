import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextTabs
import CmuxNextFocus
import CmuxNextLayout
import CmuxNextSettings
import os

// Tab strip intents -> daemon commands. Local-only state (selection,
// session browser tabs) changes in place; everything else is one command
// shown at once through a store intent where the store has one.
extension PaneController {
    func handle(_ intent: TabStripIntent) {
        switch intent {
        case .select(let id):
            services.actionJournal.recordUIEvent(
                kind: .focus,
                targetKind: "tab",
                actionID: "tabStrip.select",
                workspaceID: state?.workspaceID,
                tabID: id.rawValue,
                paneID: paneKey,
                windowID: state?.id
            )
            select(id)
        case .close(let id, _):
            services.actionJournal.recordUIEvent(
                kind: .close,
                targetKind: "tab",
                actionID: "tabStrip.close",
                workspaceID: state?.workspaceID,
                tabID: id.rawValue,
                paneID: paneKey,
                windowID: state?.id
            )
            CloseUndoToasts.close(in: self, [id])
        case .closeOthers(let keep):
            let closing = stripModel.closedByCloseOthers(keeping: keep)
            for id in closing {
                services.actionJournal.recordUIEvent(
                    kind: .close,
                    targetKind: "tab",
                    actionID: "tabStrip.closeOthers",
                    workspaceID: state?.workspaceID,
                    tabID: id.rawValue,
                    paneID: paneKey,
                    windowID: state?.id
                )
            }
            CloseUndoToasts.close(in: self, closing, selecting: stripModel.selectionKeeping(keep))
        // Pinned tabs after `id` stay, as in Chrome.
        case .closeToRight(let id):
            let closing = stripModel.closedByCloseToRight(of: id)
            for closedID in closing {
                services.actionJournal.recordUIEvent(
                    kind: .close,
                    targetKind: "tab",
                    actionID: "tabStrip.closeToRight",
                    workspaceID: state?.workspaceID,
                    tabID: closedID.rawValue,
                    paneID: paneKey,
                    windowID: state?.id
                )
            }
            CloseUndoToasts.close(in: self, closing, selecting: stripModel.selectionKeeping(id))
        case .reorder(let id, _, let to):
            services.actionJournal.recordUIEvent(
                kind: .move,
                targetKind: "tab",
                actionID: "tabStrip.reorder",
                workspaceID: state?.workspaceID,
                tabID: id.rawValue,
                paneID: paneKey,
                windowID: state?.id
            )
            StripOrder.reorder(id, to: to, in: self)
        case .reorderTabs(let order):
            services.actionJournal.recordUIEvent(
                kind: .move,
                targetKind: "tab",
                actionID: "tabStrip.reorderTabs",
                workspaceID: state?.workspaceID,
                paneID: paneKey,
                windowID: state?.id
            )
            StripOrder.reorder(toward: order, in: self)
        case .newTab(_, let opensWorkspace, let sameKind):
            StripNewTab.request(pane: paneKey, machineID: daemon.machineID, opensWorkspace: opensWorkspace, sameKind: sameKind) {
                _ = services.registry.perform($0, invocation: $1)
            }
        case .pin(let id), .unpin(let id):
            let pinning: Bool = { if case .pin = intent { true } else { false } }()
            services.actionJournal.recordUIEvent(
                kind: pinning ? .pin : .unpin,
                targetKind: "tab",
                actionID: pinning ? "tabStrip.pin" : "tabStrip.unpin",
                workspaceID: state?.workspaceID,
                tabID: id.rawValue,
                paneID: paneKey,
                windowID: state?.id
            )
            setPinned(id, pinned: pinning)
        case .rename(let id): rename(id)
        case .renameCommitted(let id, let name):
            services.actionJournal.recordUIEvent(
                kind: .rename,
                targetKind: "tab",
                actionID: "tabStrip.rename",
                workspaceID: state?.workspaceID,
                tabID: id.rawValue,
                paneID: paneKey,
                windowID: state?.id,
                title: name
            )
            commitRename(id, name: name)
        case .duplicate(let id):
            services.actionJournal.recordUIEvent(
                kind: .open,
                targetKind: "tab",
                actionID: "tabStrip.duplicate",
                workspaceID: state?.workspaceID,
                tabID: id.rawValue,
                paneID: paneKey,
                windowID: state?.id
            )
            newTerminalTab(cwd: tab(id)?.cwd)
        // The speaker click runs Mute Tab, the menu's, palette's and CLI's one path.
        case .toggleAudioMute(let id):
            _ = services.registry.perform(BrowserTabAudio.toggleActionID,
                                          invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id.rawValue), origin: .user))
        // A tab's double-click runs Toggle Pane Zoom on this pane, Cmd-Shift-Return's one path.
        case .toggleZoom:
            _ = services.registry.perform(PaneToolbar.zoom, invocation: Self.zoomInvocation(pane: paneKey, machineID: daemon.machineID))
        case .moveToNewSplit(let id, let direction):
            guard let tab = tab(id) else { return }
            services.actionJournal.recordUIEvent(
                kind: .split,
                targetKind: "tab",
                actionID: "tabStrip.moveToNewSplit",
                workspaceID: state?.workspaceID,
                tabID: id.rawValue,
                paneID: paneKey,
                windowID: state?.id
            )
            TabMoves.toNewSplit(tab, pane: pane, edge: direction == .right ? .right : .bottom, services: services)
        case .moveToNewColumn(let id):
            guard let tab = tab(id) else { return }
            services.actionJournal.recordUIEvent(
                kind: .move,
                targetKind: "tab",
                actionID: "tabStrip.moveToNewColumn",
                workspaceID: state?.workspaceID,
                tabID: id.rawValue,
                paneID: paneKey,
                windowID: state?.id
            )
            TabMoves.toNewColumn(tab, anchor: pane, services: services)
        case .dragBegan(let start): services.dragSession.begin(start, from: self)
        case .groupDragBegan(let start): services.dragSession.beginGroup(start, from: self)
        case .toggleGroupCollapsed, .moveGroup, .addToGroup, .removeFromGroup, .group, .createGroup:
            services.actionJournal.recordUIEvent(
                kind: .command,
                targetKind: "tabGroup",
                actionID: "tabStrip.group",
                workspaceID: state?.workspaceID,
                paneID: paneKey,
                windowID: state?.id
            )
            handleGroup(intent)
        }
    }

    /// Toggle Pane Zoom for pane `pane` (a tab's double-click): the pane, not the tab, so a window's
    /// own page or browser tab, which the store does not list, zooms its pane too.
    static func zoomInvocation(pane: String, machineID: String? = nil) -> ActionInvocation {
        ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane), origin: .user).onMachine(machineID)
    }

    /// A user selection (strip click, shortcut, palette, CLI): goes through
    /// the focus coordinator, which selects and focuses (`applySelection`).
    /// An action run without view-change permission selects nothing.
    func select(_ id: StripTabID, source: FocusEvent.Source = .intent) {
        drawIfOnScreen("select")
        // The record can list the tab a main-actor hop before this strip (the focus topology) does: else the select is dropped.
        if stripIsStale { syncStripFromStore() }
        // `pane_intents_select`: only a switch this action may show is timed (a refused one never ends its interval); a user's switch may end
        // link-tab opener relations (Chrome's rule); a person's (a click, a shortcut, the palette: not a script) feeds the close rule.
        let plan = PaneIntentRules.select(source: source.rawValue, alreadySelected: stripModel.selectedID == id, hasWorkspace: workspace != nil,
                                          viewChangeAllowed: ActionRunScope.viewChangeAllowed(), personsAction: ActionRunScope.isPersonsAction())
        if plan.timesSwitch { DebugTabSwitch.began(self) }
        if plan.endsOpeners { services.cache.pageRequests.openers.userActivated(from: selectedTab?.surface, to: tab(id)?.surface) }
        if plan.personSelects { state?.selection.closeRule.personSelects(id.rawValue, in: paneKey) }
        switch plan.route {
        case .focus: workspace?.focus.send(.selectTab(pane: paneKey, tab: id.rawValue, source: source))
        case .apply: applySelection(id)
        case .drop: return
        }
    }

    /// Selects `id` and shows it; called by the focus applier, never moves focus.
    func applySelection(_ id: StripTabID) {
        guard stripModel.selectedID != id || currentTabKey != id.rawValue, let state else { return }
        DebugTabSwitch.mark(self, "focus")
        BenchSpans.measure("switch.select") {
            state.selection.select(id.rawValue, in: paneKey)
            setStripSelection(id)
        }
        DebugTabSwitch.mark(self, "strip")
        BenchSpans.measure("switch.showSelected") { presentSelection() }
        DebugTabSwitch.mark(self, "present")
        BenchSpans.measure("switch.remap") { remapViewedTab() }
        BenchSpans.measure("switch.record") { services.windows.recordSaver.stateDidChange(state) }
        DebugTabSwitch.mark(self, "record")
        DebugTabSwitch.shown(self, in: view.window)
    }

    /// Selects the visible neighbor `offset` tabs away, wrapping; a tab
    /// inside a collapsed group is skipped, as the strip does not show it.
    func selectAdjacent(_ offset: Int) {
        guard let next = stripModel.adjacentVisibleTab(from: stripModel.selectedID, offset: offset) else { return }
        select(next)
    }

    /// New terminal tab in this pane. `typing` is sent to the new shell
    /// once the tab exists (config command actions). `keep` makes the
    /// terminal outlive the tab; by default the daemon ends it after the
    /// reap grace period once its last tab closes. `fromSelectedTab` (New
    /// Terminal Tab itself) starts it in a selected agent's cwd (#16620);
    /// other callers (config commands, account logins) keep the pane's.
    /// `typingAhead` names a new tab page whose `!` type-ahead the shell
    /// gets after `typing`, drained until nothing new arrived (NewTabTypeAhead).
    /// `then` runs after creation and local selection; Home's outbound placement instead owns
    /// selection in the destination. `daemonResolvesCwd` (a
    /// terminal opened from the docked agent chat) sends only an explicit
    /// `cwd` and lets the daemon's resolver pick the rest
    /// (NEW-TERMINAL-INHERITS-CWD).
    func newTerminalTab(cwd: String? = nil, typing text: String? = nil, running program: [String]? = nil, named name: String? = nil,
                        typingAhead page: String? = nil, keep: Bool? = nil,
                        fromSelectedTab: Bool = false, daemonResolvesCwd: Bool = false,
                        placementOwner: Bool = false, whenMade: (@MainActor (SurfaceID) -> Void)? = nil,
                        then: (@MainActor (SurfaceID) -> Void)? = nil) {
        drawIfOnScreen("new terminal tab")
        // Placement owns selection in Home: selecting its provisional or real tab here releases
        // the outbound hold and flashes Home's strip before the move callback runs.
        // A caller callback may only notify or close a source page; only a callback that owns
        // placement suppresses the normal selection.
        let homePlacement = HomeDockOpens.opensBeside(pane, services: services)
        let ownsPlacement = placementOwner || (then == nil && homePlacement)
        let selectHere = !ownsPlacement
        // Nothing opens in Home's dock: without a placement of the caller's, the tab moves beside it.
        let then = then ?? HomeDockOpens.placing(pane, services: services, focus: true, then: nil)
        let handle = pane.handle
        // From an agent tab, the agent's cwd (#16620), asked when the tab is made.
        let agent = cwd == nil && fromSelectedTab && !daemonResolvesCwd ? selectedAgentView : nil
        // A selected agent chat's exact folder at once (NewTerminalStart.folder); the page's own
        // answer above still wins when it comes.
        let cwd = daemonResolvesCwd ? cwd : cwd ?? (fromSelectedTab ? (daemon.isLocal ? nil : selectedTab.flatMap { services.agentTabs.terminalFolder(of: $0.id, on: daemon) }) ?? NewTerminalStart.inherited(besides: selectedTab, in: pane, services: services) : nil) ?? selectedTab?.cwd
        // From another machine's terminal (an SSH tab in a mixed pane), a terminal on that machine (cx-2s5t).
        if fromSelectedTab, text == nil, page == nil,
           services.remoteTerminals.openTerminal(besides: selectedTab, in: pane, home: daemon, cwd: cwd) {
            if homePlacement { HomeDockOpens.cancel(pane, services: services) }
            return
        }
        let startCwd = cwd ?? NewTerminalStart.fallbackFolder(in: pane, on: daemon)
        let workspace = services.workspaceKey(of: pane)
        guard let connection = daemon.connection else {
            if homePlacement { HomeDockOpens.cancel(pane, services: services) }
            return
        }
        let intent = self.workspace?.beginFocusIntent()
        // The window's keys wait until the new terminal has the keyboard (cx-wb5.76); a creation that types its own text first keeps the keys where they are.
        let window = self.workspace == nil || text != nil || page != nil ? nil : view.window
        let size = newTerminalSize // the PTY starts at the grid this pane's view will fit, so the first frame is final (NewTerminalGrid)
        let command = NewTerminalTabCommand(pane: handle, options: SpawnOptions(cwd: startCwd, size: size, workspace: workspace, keep: keep))
        if text == nil, page == nil, command.isOptimistic(on: daemon) {
            return newTerminalTabNow(command, agent: agent, intent: intent, window: window,
                                     selectHere: selectHere, homePlacement: homePlacement, then: then)
        }
        let keys = services.keyRouter.creationInputCoordinator.begin(in: window, generation: intent, machine: daemon.machineID, newTerminal: true)
        services.registry.track(Task { [services, daemon] in
            var made: SurfaceID? // nil: refused, and the keys typed for the tab go with it
            defer { services.keyRouter.creationInputCoordinator.resolve(keys, landed: made != nil, in: window, madeTab: { [made] in made.flatMap { daemon.store.locatedTab(surface: $0)?.tab.id } }, madeSurface: made?.rawValue) } // a read that hears the tab list: the hold's wake-up
            do {
                var start = startCwd
                if let agent, let agentCwd = await agent.workingContext()?.cwd, WorkingURL.isDirectory(agentCwd) { start = agentCwd }
                let target = try await daemon.store.daemonTarget(handle)
                // `program` (a Cloud v2 chat's machine terminal): the tab's own program, so `text` is never typed into a shell.
                var ran: SurfaceCreated?
                if let program, let workspace { ran = try await connection.newTab(running: program, name: name, in: target, workspace: workspace, cwd: start, size: size) }
                let plain: SurfaceCreated? = ran == nil ? try await connection.newTab(in: target, options: SpawnOptions(cwd: start, size: size, workspace: workspace, keep: keep)) : nil
                guard let created = ran ?? plain else { return nil }; BenchSpans.mark("daemon.newTab.returned")
                whenMade?(created.surface) // before the text goes and the tab is selected: what its cell needs from its first frame
                if let text, ran == nil { try await connection.send(created.surface, text: text) }
                if let page {
                    try await services.newTabTypeAhead.drain(page) { try await connection.send(created.surface, text: $0) }
                }
                if selectHere {
                    selectWhenReported(surface: created.surface)
                    self.workspace?.expectFocus(on: created.surface, generation: intent)
                }
                made = created.surface
                then?(created.surface)
                return nil
            } catch {
                if homePlacement { HomeDockOpens.cancel(self.pane, services: services) }
                daemon.logger.error("new-tab failed: \(String(describing: error), privacy: .public)")
                return ActionWorkFailure("new-tab", error)
            }
        })
    }

    /// ``newTerminalTab(cwd:typing:typingAhead:keep:fromSelectedTab:daemonResolvesCwd:then:)`` that
    /// waits for nothing (Ctrl-`, ctrl-backtick-instant): the stand-in tab is in the store, selected
    /// and shown in this turn, so it draws in the key's frame; `new-tab` runs behind it, and the
    /// daemon's tab takes its place (``NewTerminalTabCommand``). The keys typed meanwhile wait for
    /// the daemon's terminal and go only into it: the stand-in's tab is their lane (`NewTerminalKeys`).
    private func newTerminalTabNow(_ command: NewTerminalTabCommand, agent: AgentPaneView?, intent: UInt64?, // perf-hot: 10ms new-tab (the terminal stand-in shows in the key's turn)
                                   window: NSWindow?, selectHere: Bool,
                                   homePlacement: Bool, then: (@MainActor (SurfaceID) -> Void)?) {
        // task-owner: the selected agent's cwd, read while the stand-in shows (#16620)
        let agentCwd = agent.map { agent in
            Task { @MainActor () -> String? in
                guard let cwd = await agent.workingContext()?.cwd, WorkingURL.isDirectory(cwd) else { return nil }
                return cwd
            }
        }
        let pending = BenchSpans.measure("newTerminal.intend") { command.intendNow(on: daemon, cwd: agentCwd) }
        let keys = services.keyRouter.creationInputCoordinator.begin(in: window, generation: intent, tab: pending.tab, machine: daemon.machineID, newTerminal: true, standInSends: daemon.queuesCreatingInput)
        if selectHere { selectWhenReported(surface: pending.surface) }
        // After the workspace's create before it (a Ctrl-` on a split still in flight names that split's pane once the
        // daemon made it), as Cmd-D, New Column and New Row go (`WorkspaceContentController.pendingCreate`).
        let previous = self.workspace?.pendingCreate
        let work: ActionWork = Task { [services, daemon] in
            var made: SurfaceID?
            defer { services.keyRouter.creationInputCoordinator.resolve(keys, landed: made != nil, in: window, madeTab: { [made] in made.flatMap { daemon.store.locatedTab(surface: $0)?.tab.id } }, madeSurface: made?.rawValue) } // a read that hears the tab list: the hold's wake-up
            await previous?.value
            do {
                let created = try await pending.send(); BenchSpans.mark("daemon.newTab.returned")
                // The swap moved the selection already (NewTabSuccession); a pane still on the stand-in follows it (its `successor`'s).
                if selectHere {
                    if (successor ?? self).stripModel.selectedID?.rawValue == pending.tab { selectWhenReported(surface: created.surface) }
                    self.workspace?.expectFocus(on: created.surface, generation: intent)
                }
                made = created.surface
                then?(created.surface)
                return nil
            } catch {
                if homePlacement { HomeDockOpens.cancel(self.pane, services: services) }
                if error is NewTerminalTabCancelled { return nil } // the person closed the stand-in first
                daemon.logger.error("new-tab failed: \(String(describing: error), privacy: .public)")
                return .create("new-tab", error)
            }
        }
        self.workspace?.pendingCreate = work
        // A refusal never vanishes: the stand-in rolls back and the refusal shows where refusals show (rule a).
        services.registry.trackRollingBack("newSurface", work)
    }

    /// New browser tab in this pane (`PaneBrowserTabOpener`), selected and
    /// focused when it lands unless `background`. False when refused.
    @discardableResult
    func newBrowserTab(url: URL? = nil, engine requested: String? = nil, inherited: String? = nil,
                       adopting child: (any BrowserTab)? = nil, background: Bool = false, profile: String? = nil,
                       notice: String? = nil, opener: SurfaceID? = nil, placementOwner: Bool = false,
                       split: BrowserTabSplitRequest? = nil, then: (@MainActor (SurfaceID) -> Void)? = nil) -> Bool {
        drawIfOnScreen("new browser tab")
        return PaneBrowserTabOpener(controller: self).open(url: url, engine: requested, inherited: inherited, adopting: child, background: background,
                                                           profile: profile, notice: notice, opener: opener, placementOwner: placementOwner,
                                                           split: split, then: then)
    }

    /// Several tabs (close others, to the left, to the right) close in one
    /// daemon commit with `batch-close-v1` (`close-tabs`). Like a single
    /// close (`closeCommand`), it only detaches their terminals, so the daemon
    /// reaps them after its grace period and Reopen Closed Tab can show them
    /// again meanwhile. One tab, or an older daemon, takes one command per tab.
    /// The tabs leave the visible state now through one close intent on the
    /// store (`DaemonStore.intendClose`), the same log as the creates: they stay
    /// out until the daemon's records drop them, and come back only when the
    /// daemon refused the close (tab-spam-race).
    func close(_ ids: [StripTabID]) {
        guard let prepared = prepareClose(ids) else { return }
        Self.send([prepared], from: self, userClose: CloseUndoToasts.isUserClose)
    }

    /// The local half of a close of `ids`: app-local tabs and tabs still being
    /// created go now; the daemon tabs leave the visible state through one
    /// close intent, and the pane starts leaving when its last tab goes. Nil
    /// when no daemon tab is left to close. The caller sends the returned
    /// commands (alone, or with other panes' in one batch, `PaneController.close(_:)`)
    /// and then calls its `finish`.
    func prepareClose(_ ids: [StripTabID]) -> PreparedTabClose? {
        guard !ids.isEmpty else { return nil }
        var commands: [DaemonService.CloseRun] = [], surfaces: [SurfaceID] = [], keys: [String] = []
        let closeSizing = LayoutSizingCoordinator.closePolicy(daemon: daemon, layoutModel: workspace?.layoutModel)
        for id in ids {
            // A mirror's close takes the mirror out; the tab and its page stay in their own pane.
            if isMirror(id) {
                services.tabMirrors.remove(id.rawValue, from: paneKey) // its strip maps again (observed)
                continue
            }
            if id.rawValue.hasPrefix(LocalBrowserTab.prefix) {
                state?.localBrowserTabs[paneKey].removeAll { $0.id == id.rawValue }
                services.cache.release(id.rawValue)
                continue
            }
            if BenchSpans.measure("closeLocalTab", { services.closeLocalTab(id.rawValue) }) { continue }
            if daemon.cancelCreation(tab: id.rawValue) { services.keyRouter.creationInputCoordinator.drop(tab: id.rawValue, in: view.window); continue }
            guard let rawTab = tab(id) else { continue }
            let tab: TabModel
            if ProvisionalTab.isProvisional(surface: rawTab.surface) {
                if let replaced = daemon.store.creations.replacement(ofStandIn: id.rawValue, in: pane),
                   !ProvisionalTab.isProvisional(surface: replaced.surface) {
                    tab = replaced
                } else {
                    services.keyRouter.creationInputCoordinator.drop(tab: id.rawValue, in: view.window)
                    if daemon.store.creations.isUnderway(standIn: id.rawValue) {
                        closeStandInTabWhenCreated(id: id.rawValue, paneHandle: pane.handle, daemon: daemon)
                    }
                    continue
                }
            } else {
                tab = rawTab
            }
            surfaces.append(tab.surface)
            keys.append(tab.id)
            // Built from the records before the intent takes the tabs out of them.
            let command = daemon.closeCommand(for: tab, closeSizing: closeSizing)
            commands.append((command.label, command.run))
            // Its terminal's only view closes: that session may end it.
            if tab.kind == .remoteTerminal { services.remoteTerminals.viewClosed(tab) }
        }
        let daemon = daemon
        let store = daemon.store
        let transaction = store.intendClose(surfaces)
        BenchSpans.measure("pane.apply") { apply(snapshot()) }
        guard !commands.isEmpty else { return nil }
        // Its last tab closes: the whole pane leaves now, its neighbours springing into its space
        // (close-animation DESIGN.md); the strip has nothing left to animate.
        let paneClose = stripModel.tabs.isEmpty ? showPaneClose() : nil
        return PreparedTabClose(surfaces: surfaces, commands: commands) { [self, services] failed, unknown in
            // `pane_intents_close_settle`: a refused close shows what the daemon kept; one that missed its deadline under load usually still lands,
            // so the tabs stay out until a snapshot ordered after the closes; else read-your-writes at the daemon's event sequence.
            let sequence = transaction != nil && !failed && !unknown ? await daemon.connection?.eventSequence() : nil
            let plan = PaneIntentRules.closeSettle(hasTransaction: transaction != nil, failed: failed, unknown: unknown, hasSequence: sequence != nil)
            if let transaction {
                switch plan.settle {
                case .none: break
                case .reject: store.rejectIntent(transaction)
                case .nextSnapshotAndRefresh: store.noteSettledAtNextSnapshot(transaction); await store.refresh()
                case .atSequence: if let sequence { store.noteSettled(transaction, at: sequence) }
                case .nextSnapshot: store.noteSettledAtNextSnapshot(transaction)
                }
            }
            finishPaneClose(paneClose, failed: failed)
            for key in keys { services.cache.release(key) }
            if plan.resync { resyncStrip() }
        }
    }

    /// Closes a stand-in tab that `cancelCreation(tab:)` did not take (for example a provisional workspace's first tab
    /// when another tab/pane already exists in that workspace): waits for its daemon pane via `daemonTarget` and closes
    /// the confirmed daemon surface, never sending a stand-in surface to `close-surface` (`PaneNotReady`).
    private func closeStandInTabWhenCreated(id: String, paneHandle: CmuxNextDaemon.PaneID, daemon: DaemonService) {
        let store = daemon.store, coordinator = services.machines.reopenCoordinator, closeSizing = LayoutSizingCoordinator.closePolicy(daemon: daemon, layoutModel: workspace?.layoutModel)
        let closeToken = coordinator.beginClose(on: daemon)
        services.registry.track(Task { [weak self] in
            guard let targetPane = try? await store.daemonTarget(paneHandle),
                  let pane = store.pane(targetPane),
                  let surface = store.creations.replacement(ofStandIn: id, in: pane)?.surface,
                  !ProvisionalTab.isProvisional(surface: surface) else {
                await coordinator.endClose(closeToken, on: daemon, succeeded: false)
                return nil
            }
            let ok = await daemon.run("close-surface tab_kind=stand_in entrypoint=deferred_close") { try await $0.closeTab(surface, closeSizing: closeSizing) }
            self?.services.cache.release(id)
            await coordinator.endClose(closeToken, on: daemon, succeeded: ok)
            return nil
        })
    }

    /// Moves a tab into `target` at `index` (display order), optimistic.
    func move(_ id: StripTabID, toPane target: PaneController, index: Int) {
        guard let tab = tab(id) else { return }
        let index = StripOrder.paneIndex(forDisplayIndex: index, moving: id, in: target) // `index` is a display index
        // Focus follows only a move this client's user started (CLI and
        // agents never change this client's focus unless they ask).
        if target !== self, ActionRunScope.viewChangeAllowed() { workspace?.focus.followMovedTab(tab.id, from: paneKey) }
        TabMoves.move(tab, to: target.pane, index: index, services: services, from: self) { [weak self, weak target] ok in
            guard !ok else { return StripOrder.settle([self, target]) }
            self?.resyncStrip()
            target?.resyncStrip()
            self?.view.stripView.restoreDetachedTab(id)
        }
    }

    func setPinned(_ id: StripTabID, pinned: Bool) {
        guard let tab = tab(id) else { return }
        let surface = tab.surface
        // `tab.pin`/`tab.unpin` on a daemon with state resources, else `tab-metadata` (`pane_intents_pin`).
        let route = PaneIntentRules.pin(servesStateResources: daemon.store.servesStateResources, hasResource: tab.resourceID != nil, tabMetadata: daemon.supports(DaemonCapability.tabMetadata.rawValue))
        let resource = route == .state ? tab.resourceID : nil
        guard route != .refuse else {
            services.registry.refuse(daemon.missingCapabilityMessage(DaemonCapability.tabMetadata.rawValue))
            return
        }
        services.registry.track(Task { [services] in
            let ok = await daemon.intend("set-tab-pinned", .setTabPinned(surface: surface, pinned: pinned)) { connection in
                if let resource { return try await connection.state.setTabPinned(resource, pinned) }
                _ = try await connection.setTabPinned(surface, pinned)
            }
            if !ok { resyncStrip() }
            return withExtendedLifetime(services) { ok ? nil : "set-tab-pinned failed (see the app log)" }
        })
    }

    /// Asks for the tab's new name as a Cmd-Shift-P step that starts from its title; Return runs
    /// Rename Tab with it.
    func rename(_ id: StripTabID) {
        guard let tab = tab(id) else { return }
        services.registry.ask("renameTab", ActionInvocation(target: ActionTargetRef(kind: .tab, id: id.rawValue)),
                              ActionArgumentAsk(argument: "name", initialText: tab.displayTitle))
    }

    func commitRename(_ id: StripTabID, name: String) {
        guard let surface = tab(id)?.surface else { return }
        Task { [daemon] in
            await daemon.intend("rename-surface", .renameTab(surface: surface, name: name)) { connection in
                try await connection.renameTab(surface, to: name)
            }
        }
    }

    // MARK: Context menus

    /// A tab's menu, the same wherever it is opened on its strip: a browser
    /// tab drops what does not apply to a page.
    /// New <Kind> Tab reads as the kind `sameKind` names ("New Browser Tab").
    /// `selectionPins`: the menu is on one of several selected tabs, its rows act on all of them, and Pin pins them (true) or unpins.
    static func tabMenu(_ id: String, tab: TabModel?, keepsTab: Bool, sameKind: NewTabKind, registry: ActionRegistry, selectionPins: Bool? = nil, machineID: String? = nil) -> NSMenu {
        let menu = tabMenuEntries(id, tab: tab, keepsTab: keepsTab, registry: registry, arguments: selectionPins == nil ? [:] : ActionInvocation.tabSelectionArguments, machineID: machineID)
        // It sits in a submenu (More > New).
        func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items + menu.items.compactMap(\.submenu).flatMap(all) }
        if let item = all(menu).first(where: { ActionRegistry.menuRun(of: $0)?.id == "newTab.ofKind" }),
           let title = registry.title(for: sameKind.newActionID) {
            item.title = title
        }
        return selectionPins.map { menu.namingTabSelection(pins: $0) } ?? menu
    }

    private static func tabMenuEntries(_ id: String, tab: TabModel?, keepsTab: Bool, registry: ActionRegistry, arguments: [String: ActionValue], machineID: String?) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: id)
        // Home keeps its own tab: no promote entries (TabPromotion).
        let kept = Set(TabPromotion.menuRemovals(keepsTab: keepsTab))
        guard let tab, tab.kind == .browser else {
            // Hibernation discards a page; a terminal has none (Restart only once its shell ended).
            // Reload, Mute and Picture in Picture are a page's rows (Chrome's Reload, Mute Site).
            let pageRows: Set<ActionID> = ["hibernateTab", "wakeTab", "neverHibernateSite", "toggleTabAudioMute", "reloadTab", PictureInPictureHandlers.actionID]
            let entries = registry.contextMenuEntries(for: .tab, removing: kept.union(pageRows).union(TabRestart.hiddenMenuItems(tab)))
            return registry.makeContextMenu(for: .tab, target: target, entries: entries, arguments: arguments, customize: true, machineID: machineID)
        }
        // A browser tab offers the engine it is not on.
        let other: ActionID = tab.browserEngine == BrowserEngineTag.cef.rawValue ? "browser.openInChromium" : "browser.openInWebKit"
        // Keep-running does not apply to a page.
        let entries = registry.contextMenuEntries(for: .tab, removing: kept.union([other, "terminal.keep", TabRestart.action]))
        return registry.makeContextMenu(for: .tab, target: target, entries: entries, implied: .browserFocused, arguments: arguments, customize: true, machineID: machineID)
    }

    func contextMenu(for target: TabContextTarget) -> NSMenu? {
        let registry = services.registry
        switch target {
        case .tab(let id, let selection):
            // Building the menu selects nothing and moves no focus (#24913: the selection's focus
            // move made a Chromium page window key inside the right-click). The rows act on the
            // right-clicked tab, or on the selection it is one of (`AppActionContext.actionTabs`).
            let menu = Self.tabMenu(id.rawValue, tab: tab(id), keepsTab: TabPromotion.staysPut(tab: id.rawValue, in: workspace?.workspace),
                                    sameKind: NewTabKind.of(id.rawValue, tab: tab(id), services: services),
                                    registry: registry, selectionPins: selection.count > 1 ? stripModel.pinsAll(selection) : nil, machineID: daemon.machineID)
            if selection.count <= 1 { prependOwnRows(to: menu, tab: id.rawValue, model: tab(id)) }
            return (services.agentTabs.isAgentTab(id.rawValue, machine: daemon.machineID) ? menu.namingAgentChatLink() : menu).themeRows(in: view.themeScope.fullStrength)
        case .group(let group), .savedGroup(let group):
            let saved = daemon.store.savedTabGroups.contains { $0.openGroup?.rawValue == group.rawValue }
            return registry.makeContextMenu(for: .tabGroup, target: ActionTargetRef(kind: .tabGroup, id: group.rawValue),
                                            entries: TabGroupPinMenu.entries(saved: saved, registry: registry), customize: true).themeRows(in: view.themeScope.fullStrength)
        case .emptyStrip: // The tab bar's menu, the strip's or the vertical list's (makeTabStripMenu), with the address bar's layout row.
            let menu = registry.makeTabStripMenu(target: ActionTargetRef(kind: .pane, id: paneKey), machineID: daemon.machineID)
            return SearchBarLayoutMenuRow.add(to: menu, settings: services.settings).themeRows(in: view.themeScope.fullStrength)
        case .newTabButton:
            // The engine menu predicts a Chromium tab (ChromiumWarmup).
            services.chromiumWarmup.chromiumLikely(.newTabMenu)
            return registry.makePaneCreationMenu(target: ActionTargetRef(kind: .pane, id: paneKey), machineID: daemon.machineID)
                .themeRows(in: view.themeScope.fullStrength)
        }
    }

    /// The right-clicked tab's own first rows: Switch to Chat or Switch to Terminal on half of a terminal and chat pair
    /// (the pane toolbar's toggle is gone, user 2026-11-13), and on the selected tab the shown content's own rows (the
    /// docked Home's Chief Actions).
    private func prependOwnRows(to menu: NSMenu, tab id: String, model: TabModel?) {
        let toggle = model.map { terminalChatSwitchRows(tab: id, model: $0) } ?? []
        let content = stripModel.selectedID?.rawValue == id ? view.toolbar?.contentRows() ?? [] : []
        Self.prepend(toggle + content, to: menu)
    }

    /// Switch to Chat or Switch to Terminal for tab `id` (`model`) on half of a terminal and chat pair, else none:
    /// the tab's right-click leads with it (the pane's ⋮ that also did went with
    /// https://github.com/manaflow-ai/cmux/issues/53356). One walk of the machines' agents per menu, as the key's own.
    func terminalChatSwitchRows(tab id: String, model: TabModel) -> [NSMenuItem] {
        guard TerminalChatHandler.offersToggle(on: model, services: services) else { return [] }
        return Self.terminalChatRows(tab: id, registry: services.registry, machineID: daemon.machineID)
    }

    /// Toggle Terminal and Chat's row for tab `id`, running the action on that tab as its key does on the focused one;
    /// titled by the way it goes (the action's target title: Switch to Chat, Switch to Terminal).
    static func terminalChatRows(tab id: String, registry: ActionRegistry, machineID: String?) -> [NSMenuItem] {
        let menu = registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: id), entries: [.action(terminalChatToggle)],
                                            machineID: machineID)
        let rows = menu.items
        menu.removeAllItems()
        return rows
    }

    /// Puts `rows` first in `menu`, a separator after them.
    static func prepend(_ rows: [NSMenuItem], to menu: NSMenu) {
        guard !rows.isEmpty else { return }
        if !menu.items.isEmpty { menu.insertItem(.separator(), at: 0) }
        for (index, row) in rows.enumerated() { menu.insertItem(row, at: index) }
    }

    /// Toggle Terminal and Chat (`palette.toggleTerminalChat`): the tab right-click's row runs it, as its key does.
    static let terminalChatToggle: ActionID = "palette.toggleTerminalChat"
}

/// Leo, 2026-11-03: "cmd t it makes it... then removes it after a second". A workspace that draws nothing maps no
/// strip, so the store's tab replacing Cmd-T's stand-in left the strip. The person acting on a pane whose workspace
/// view shows means it is on screen: it draws again, and the drift is logged (`workspace.draws`).
extension PaneController {
    func drawIfOnScreen(_ reason: StaticString) {
        guard isSuspended, let workspace, workspace.contentView.window != nil,
              !workspace.contentView.isHiddenOrHasHiddenAncestor else { return }
        Logger(subsystem: "com.cmuxterm.app.next", category: "workspace.draws").error(
            "suspended pane on screen: \(workspace.workspace.id, privacy: .public) reason=\(reason, privacy: .public)")
        if workspace.drawsNothing { workspace.followAttention() } else { resume() }
    }
}
