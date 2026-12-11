import AppKit
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextHome
import CmuxNextHomeEngine
import CmuxNextLayout
import CmuxNextSettings
import CmuxNextSidebar

extension AppActions {
    static func bindWorkspaces(_ services: AppServices) {
        let registry = services.registry
        registry.bind("newTab", invoke: { newWorkspace(services, $0) })
        registry.bindEffect("closeWorkspace", effect: { closeWorkspace(services, $0) })
        registry.bindEffect("renameWorkspace", effect: { invocation in
            guard let workspace = scope(services, invocation).workspace, let key = workspace.key else { return .done }
            if let name = invocation["name"]?.stringValue, !name.isEmpty {
                // The daemon that owns the workspace (a remote host's row too), not the active window's. The name
                // shows in its store now; a failure takes it back and says why, as the inline rename does (#26382).
                let daemon = services.machines.daemon(forWorkspace: workspace.id) ?? services.activeDaemon
                return daemon.intentEffect("rename-workspace", .renameWorkspace(key: key, name: name)) { _ = try await $0.renameWorkspace(key, to: name) }
            }
            guard let window = renameRowWindow(workspace, services) else {
                if let reason = renameRowReason(workspace, services) {
                    services.registry.refuse(reason)
                    return .done
                }
                // No list row to edit (a pinned workspace draws as a tile or top row): a Cmd-Shift-P step,
                // pinned to this workspace, as Rename Screen does off the screen bar.
                var asking = invocation
                asking.target = ActionTargetRef(kind: .workspace, id: workspace.id)
                if !services.registry.ask("renameWorkspace", asking, ActionArgumentAsk(argument: "name", initialText: workspace.displayName)) {
                    services.registry.refuse(RefusalStrings.workspaceNotInSidebar)
                }
                return .done
            }
            // The name field opens on the row in the window that lists it, which comes forward.
            if window !== services.windows.active { services.windows.bringToFront(window) }
            window.sidebar.container.beginRename(workspace: SidebarWorkspaceID(workspace.id))
            return .done
        })
        AppActionContext(services: services).setTargetReason("renameWorkspace") { [weak services] invocation in
            guard let services, invocation["name"]?.stringValue?.isEmpty ?? true, let workspace = scope(services, invocation).workspace else { return nil }
            return renameRowReason(workspace, services)
        }
        // Next / previous sidebar item and Cmd-1…9: one walk over every
        // visible item in shown order (SIDEBAR-NUMBERING-AND-STEPPING).
        // Workspaces as tabs' Cmd-Shift-] / [ pass `scope` (workspaces only, wrapping); the table holds them
        // only while its Debug tunable is on.
        registry.bind("nextSidebarTab", invoke: { SidebarNavigation.step(by: 1, scope: $0["scope"]?.stringValue, services) })
        registry.bind("prevSidebarTab", invoke: { SidebarNavigation.step(by: -1, scope: $0["scope"]?.stringValue, services) })
        registry.includesWorkspaceTabKeys = { SidebarTunables.workspacesAsTabsOn }
        registry.bind("selectWorkspaceByNumber", invoke: { invocation in
            guard let number = invocation["index"]?.intValue else { return }
            SidebarNavigation.select(number: number, services)
        })
        // The native Home tab (HomePageTab), the channels Home tab (HomeChannelsPageTab) and in DEBUG the Home
        // fixture: registered at launch so a restored tab finds its provider (not blank).
        services.pages.register(HomePageTab(services: services))
        registry.bind("home.tab", invoke: { _ = HomePageTab.open(services, focus: $0.allowsViewChange) })
        services.pages.register(HomeChannelsPageTab.make(services))
        // The docked Home's tab (HomeDockTab): the Messages or Channels view (the sidebar's Home or Channels entry).
        services.pages.register(HomeDockTab(services: services))
        #if DEBUG || CMUX_BENCH_HOOKS
        services.pages.register(DebugHomeNativeFixture(openPanel: services.openPanel, homes: services.home.chiefHomes))
        #endif
        registry.bind("home.channels") { _ = HomeChannelsPageTab.open(services) }; services.onboarding.chief.bindMeetChief(into: registry)
        // Home = the home workspace and its left dock (cx-ebm.59.5), in the active window or the one that has it;
        // the sidebar's Home entry, so a dock showing Channels goes back to Messages (cx-frn2y).
        registry.bind("home.show") { if showHome(services), services.home.dockMode == .channels { HomeDockTab.view(services)?.switchTo(.messages) } }
        HomeChannelsSetting().bind(into: registry, settings: { [weak services] in services?.settings }, unavailable: RefusalStrings.homeNotReady)
        // The composer's attach button as an action (home.attachFiles): a path
        // goes to the shown Home composer through its own intake (as a drop);
        // without one the shown composer opens its file picker.
        registry.bind("home.attachFiles", invoke: { invocation in
            guard let view = HomeNativeTranscriptView.shown(in: services.windows.active?.window), view.canAttach else {
                services.registry.refuse(RefusalStrings.homeAttachNoHome)
                return
            }
            guard let path = invocation["path"]?.stringValue, !path.isEmpty else {
                view.pickFiles()
                return
            }
            if view.attachFiles(paths: [path], via: .drop) == .missingFile {
                services.registry.refuse(RefusalStrings.homeAttachNoFile(path))
            }
        })
        // Reply to Selection (Cmd-Shift-R on Home, the palette): the same path as the transcript's menu item.
        registry.bind("home.replyToSelection") {
            guard let view = HomeNativeTranscriptView.shown(in: services.windows.active?.window), view.replyToSelection() else {
                services.registry.refuse(RefusalStrings.homeReplyNoSelection)
                return
            }
        }
        // The Home page's New Message, Invite, New Chief, Archive Chief and Open Conversation.
        bindHomeConversations(services)
        ChiefParticipantActions.bindSetMyPicture(into: services.registry, connection: { services.home.connection }, window: { services.windows.active?.window })
        bindHomeGroups(services)
        bindHomeMessaging(services)
        // Edit Chief…, Set Chief Model…, Set Chief Effort… and Make Agent a Chief… (`cmux chief edit|engine|adopt`).
        HomeChiefRegistryActions(connection: { services.home.connection }, conversations: { services.home.homeStore.rows.filter { !services.home.isCloudConversation($0.id) }.map(\.summary) },
                                 deleted: { services.home.directory.deletedLocalChiefs }, openEditor: { chief in
            guard !services.home.dock.isClassic else { return HomeChiefRegistryActions.editNeedsChannels }
            openChannelsRoute("/chief/\(chief)/edit", services) { _ in services.registry.refuse(HomeChiefRegistryActions.editNeedsChannels) }
            return nil
        }).bind(into: registry)
        services.home.chiefHomes.bind(into: registry)  // Start now on a queued agent: its pill's menu, the palette, the CLI
        // Palette "Debug: Save Last 10 Seconds" (DEV and NIGHTLY) and, in DEV, Agent Messages Playground; All Themes Playground (HomeDebugActions).
        HomeDebugActions(flightRecorderOff: RefusalStrings.homeFlightRecorderOff, themeFolders: Bundle.main.resourceURL.map { [$0.appending(path: "ghostty/themes")] } ?? [], homes: services.home.chiefHomes).bind(into: registry)
                registry.bind("moveWorkspaceUp", invoke: { moveWorkspace(services, $0, by: -1) })
        registry.bind("moveWorkspaceDown", invoke: { moveWorkspace(services, $0, by: 1) })
    }

    /// Why Rename Workspace with no name cannot ask `workspace`'s name, or nil: Home, while the
    /// sidebar shows it as its Home item (no row), keeps its name. Any other workspace with no list
    /// row (a pinned tile or top row) is renamed in Cmd-Shift-P instead of its row's field.
    static func renameRowReason(_ workspace: WorkspaceModel, _ services: AppServices) -> String? {
        guard renameRowWindow(workspace, services) == nil, HomeRules.isHome(workspace) else { return nil }
        return RefusalStrings.homeKeepsItsName
    }

    /// The window whose sidebar lists `workspace`'s row: the window that owns it, else the active one.
    static func renameRowWindow(_ workspace: WorkspaceModel, _ services: AppServices) -> WindowController? {
        let windows = services.windows
        let owner = windows.actingWindow(for: workspace.id).flatMap(windows.controller(for:))
        return [owner, windows.active].compactMap { $0 }.first { $0.sidebar.model.workspace(SidebarWorkspaceID(workspace.id)) != nil }
    }

    /// New workspace (`WorkspaceSpawn` arguments: the New Tab page for a
    /// person, one terminal for a script or a `command`), shown
    /// in the active window unless `focus` is false (the CLI's default).
    /// With `activate: true` as well (`cmux open <dir>` run by a person) it
    /// also brings that window forward and activates the app
    /// (`NewWorkspaceFocus`). Rust decides each of these (`NewWorkspaceDecision`). `space.newWorkspace` runs it too.
    static func newWorkspace(_ services: AppServices, _ invocation: ActionInvocation, waited: Bool = false) {
        SidebarNewRowTimer.shared.pressed() // debug.new_workspace times the row from here
        var spawn = WorkspaceSpawn(invocation)
        let windows = services.windows
        let sourceID = invocation.target.flatMap { $0.kind == .window ? $0.id : nil }
        let sourceWindow = sourceID.flatMap(windows.controller(for:)) ?? windows.active
        let hasOpenWindow = !windows.registry.value.openWindows.isEmpty, space = spawn.profile ?? sourceWindow?.state.profileID ?? .defaultProfile, pick = windows.targetWindow(preferring: sourceID ?? sourceWindow?.state.id)
        let first = invocation["machine"] == nil && WindowProfiles.visible(windows.registry.members(of: pick), profile: space, machines: services.machines).isEmpty ? space : nil // the window shows none of it: this is its first
        // A plain one in a Space the window shows, and shows none of, while the window's own first one is on its way: that one (`FirstWorkspaces.take`).
        if first != nil, windows.states[pick]?.profileID == space, spawn.cwd == nil, spawn.name == nil, spawn.command == nil, spawn.env.isEmpty, !spawn.keep, spawn.firstChat == nil, spawn.firstBrowser == nil,
           let take = services.remoteSpaces.coordinator.firstWorkspaces.take(of: space, window: pick, stillShown: { windows.states[pick]?.profileID == space }, show: { made in guard let state = windows.states[pick], services.workspace(id: made) != nil || windows.claims.pending[made] == pick else { return false }; windows.claim(workspaceID: made, in: state); return true }, listed: { services.workspace(id: $0) != nil }, again: { var asked = invocation; (asked.target, asked.arguments["profile"]) = (invocation.target ?? ActionTargetRef(kind: .window, id: pick), .string(space.rawValue)); return services.registry.capturingRerun { newWorkspace(services, asked, waited: waited) } }) { return services.registry.trackOrRefuse(take) }
        // `machine` (App machine id; the CLI's `--session`), else a Remote Space's computer: born on
        // that session's daemon (plans/cmux-next/data-model.md 1.3; `RemoteSpaceWiring.newWorkspaceTarget`).
        let (daemon, remoteSpace, spaceRefusal) = services.remoteSpaces.newWorkspaceTarget(machine: invocation["machine"], space: space, windowID: pick)
        let focused = sourceWindow?.focusedPane
        // Rust decides (`NewWorkspaceDecision`); Swift reads the facts and acts. Who asked is the run's own origin.
        let decision = NewWorkspaceDecision(spawn, facts: NewWorkspaceDecision.Facts(
            origin: invocation.origin.rawValue, runOrigin: ActionRunScope.current?.origin.rawValue,
            focus: invocation["focus"]?.boolValue, activate: invocation["activate"]?.boolValue,
            hasMachine: invocation["machine"] != nil || (remoteSpace && daemon == nil), machineConnected: daemon?.connection != nil,
            inheritsWindowCwd: NewTerminalStart.inherits(.window), focusedOnHome: focused?.daemon === (daemon ?? services.daemon),
            hasOpenWindow: hasOpenWindow, sourceWindow: sourceWindow?.state.id,
            targetWindow: pick,
            tabs: NewWorkspaceDecision.TabFacts(services.agentTabs, on: daemon ?? services.daemon)))
        spawn.opensNewTabPage = decision.opensNewTabPage // only the person's own run opens the New Tab page and its key hold
        let focus = decision.focus
        // A person's Cmd-N starts where they work: the focused terminal's folder or the focused
        // agent chat's exact folder, unless `window-inherit-working-directory = false`.
        if decision.inheritsCwd, let focused {
            spawn.inheritedCwd = NewTerminalStart.inherited(besides: focused.selectedTab, in: focused.pane, services: services)
        }

        // Shown: the active window, or a new one when none is open. Not
        // shown (the CLI default): the most recent window lists it, or a new
        // window when none is open (a workspace never lives in no window).
        let target: String? = decision.picksTarget ? pick : nil
        if decision.refusal != nil { // the app's own words for Rust's refusal
            if let spaceRefusal { return services.registry.refuse(spaceRefusal) } // a Cloud Space's reason, shown to a person too (S26: with its fix, Sign In when signed out)
            if services.remoteSpaces.startCloudWorkspace(spawn, space: space, window: pick) { return }
            services.registry.trackOrRefuse(services.remoteSpaces.coordinator.refusal(remoteSpace && invocation["machine"] == nil ? space : nil, window: pick, waits: !waited, onItsWay: RemoteStrings.notConnected, offline: WorkspaceVerbStrings.machineNotConnected) { services.registry.capturingRerun { newWorkspace(services, invocation, waited: true) } }) // the Space's host on its way: run again once it is up, in this run's scope
            return
        }
        // A person's Cmd-N onto the New Tab page in the window they type in: every key from this
        // moment waits for the new page's field, in order (cx-kql5h), not for the workspace to show.
        let input = services.keyRouter.newTabInputCoordinator
        let keys = decision.holdsPageKeys ? input.beginIncoming(in: sourceWindow?.window) : nil
        spawn.inputToken = keys
        // The person's own new workspace with a terminal in the window they type in: every key from now is that terminal's
        // and waits for it, and the keyboard stays its until their next intent (dogfood v2.2.3: the keys went to the Chief).
        let terminalWindow = decision.holdsTerminalKeys ? sourceWindow : nil
        let creationKeys = services.keyRouter.creationInputCoordinator, terminalKeys = creationKeys.beginWorkspace(in: terminalWindow), keyWindow = terminalWindow?.window
        // Automation never competes with the person (CLAUDE.md, "Go past Chrome where cmux is scripted"): a script's, the
        // CLI's, MCP's or the socket's workspace with focus is made and listed without being shown (its create and tasks run
        // without view change), and shown once it exists only if no text input has the person's keyboard then.
        let quiet = decision.quiet ? ActionRunScope(origin: ActionRunScope.current?.origin ?? invocation.origin, allowsViewChange: false) : nil
        // In this turn: the row, and for Cmd-N's page the workspace itself, show before any daemon reply.
        let start = { BenchSpans.measure("cmdN.start") { windows.startWorkspace(spawn, on: daemon, into: target) } }
        let create = services.remoteSpaces.coordinator.firstWorkspaces.create(of: first, window: pick, on: daemon, quiet.map { ActionRunScope.carrying($0, start) } ?? start())
        let run = { services.registry.trackOrReport(Task {
            var pageMade = false
            var made: String?
            defer {
                input.endIncoming(keys, pageMade: pageMade)
                creationKeys.resolve(terminalKeys, landed: made != nil, workspace: made, in: keyWindow)
            }
            do {
                made = try await create(); BenchSpans.mark("cmdN.created")
                pageMade = true
                // A window with no controller yet (a launch window to build, a new one) has nobody typing in it: it shows.
                if let quiet, let made, let target, windows.controller(for: target)?.window?.hasTextInputKeyboard != true {
                    windows.claims.quiet.remove(made) // claimed again, out loud: shown now if listed, else when listed (reconcile)
                    // --activate runs inside the show's scope, so a window awaiting its content is raised too.
                    ActionRunScope.carrying(ActionRunScope(origin: quiet.origin, allowsViewChange: true)) {
                        windows.claimNew(workspaceID: made, window: target)
                        if focus.activatesApp { focusWindow(windows, target) }
                    }
                } else if quiet == nil, focus.activatesApp, let target {
                    focusWindow(windows, target)
                }
                return nil
            } catch is CancellationError {
                return nil // a close took it before it started (WorkspaceLanes)
            } catch {
                services.daemon.logger.error("create workspace failed: \(String(describing: error), privacy: .public)")
                return ActionWorkFailure("new workspace", error)
            }
        }, as: "newTab") }
        if let quiet { ActionRunScope.carrying(quiet, run) } else { run() } // a script's tasks keep its quiet scope
    }

    /// Close Workspace. With no target, a close pressed while the window's
    /// creates are outstanding takes the newest of them (the workspace the
    /// person just asked for, not yet shown), never the one the window still
    /// shows (cx-7cit9). Otherwise it closes the scoped workspace after the
    /// window's earlier creates and closes (`WorkspaceLanes`). The workspace
    /// is resolved at the press. A person's run that may ask about running
    /// programs keeps its row until the answer; otherwise the row leaves at the
    /// press (`WorkspaceCloseFlow`).
    private static func closeWorkspace(_ services: AppServices, _ invocation: ActionInvocation) -> ActionEffect {
        let window = services.windows.active?.state.id
        let lanes = WorkspaceLanes.shared
        if invocation.target == nil, invocation["workspace"] == nil, let window,
           lanes.closeNewestCreate(in: window, listed: { services.workspace(id: $0) != nil }, taken: { PendingWorkspaceRows.shared.remove($0); services.remoteSpaces.coordinator.firstWorkspaces.closed(key: $0) }) { return .done }
        guard let workspace = scope(services, invocation).workspace, let key = workspace.key, services.selectionCloses.canStart(workspace.id)
        else { return .done } // a second press during the close sends nothing
        // A person's close of one of several selected rows closes them all, as the sidebar's Delete does.
        if invocation.origin == .user, !invocation.closesRowOnly, let sidebar = services.windows.actingWindow(for: workspace.id).flatMap(services.windows.controller(for:))?.sidebar.model,
           case let ids = sidebar.closeTargets(for: SidebarWorkspaceID(workspace.id)), ids.count > 1 { sidebar.send(.close(ids)); return .done }
        // The workspace's own machine, for the question and the close alike. `offline`: a person's close on a machine that is
        // not connected (a paused Cloud VM): its row leaves as any other, and the close waits for the machine outside the
        // window's lane (later creates and closes never wait for it) until it connects or leaves the app (the row then lists
        // again); a row that cannot hide says why. CLI and socket closes still fail at once.
        let daemon = services.machines.daemon(forWorkspace: workspace.id) ?? services.activeDaemon, offline = !daemon.isLive && invocation.origin == .user
        let id = workspace.id, owner = services.windows.actingWindow(for: id) // the window the person closes it in
        let controller = owner.flatMap(services.windows.controller(for:)), shownAtPress = controller?.state.workspaceID == id
        // The unpinned group this close may empty (cx-rcby), read before the workspace leaves; `deleteIfEmpty` rechecks.
        let personalGroup = PersonalGroupLife(machines: services.machines).groupsClosing([id]).first
        let warn = services.settings?.snapshot.warnBeforeClosingTab ?? CmuxConfigSnapshot.warnBeforeClosingTabDefault, selected = WorkspaceCloseSelection()
        let undo = WorkspaceGroupClose.singleCloseUndo(workspace, invocation, services)
        let pinned = invocation.asksIfRunning ? WorkspaceBulkClose.pinned([(workspace, daemon)], services) : [] // a person's close of a pinned one always asks (as classic)
        let flow = WorkspaceCloseFlow(
            // Instant (ClosingWorkspaces): the row starts closing and the selection moves now, in one sidebar pass.
            hide: {
                // A person's close animates its row out even when the row leaves after their answer to the question
                // (or after the terminals' answer), past the press's window for motion (calm-sidebar-movement).
                if invocation.origin == .user { controller?.sidebar.model.noteUserIntent() }
                services.keyRouter.creationInputCoordinator.drop(closing: workspace.screens.flatMap(\.panes)) // before the window shows the next workspace: its terminal's focus takes what is held
                let hidden = !InstantClose.begin([id], in: owner, windows: services.windows).isEmpty
                selected.afterPress = controller?.state.workspaceID
                return hidden
            },
            // A pinned workspace, or a terminal that may run a program (and the warning on): the row stays until the person answers.
            mayAsk: { !pinned.isEmpty || WorkspaceClose.mayAsk([(workspace, daemon)], warn: warn) },
            // The question, when it is pinned or a terminal runs a program: on the window that lists the workspace, above its pages.
            question: {
                // Return closes (#74398): a Return typed into the terminal before the question showed presses nothing (CmuxDialogPresentation.isTypedAheadReturn).
                guard let prompt = await WorkspaceBulkClose.prompt([(workspace, daemon)], warn: warn, pinned: pinned) else { return nil }
                return {
                    await withCheckedContinuation { answer in
                        DestructiveConfirmation.present(prompt, in: controller?.window ?? services.windows.active?.window,
                                                        settings: services.settings) { answer.resume(returning: $0) }
                    }
                }
            },
            // Closed another way while the question was up (the CLI, another window): nothing to send.
            exists: { services.workspace(id: id) != nil },
            send: { hidden in
                // Told only once the close goes ahead: a cancelled question keeps the workspace's remote terminals.
                let terminals = WorkspaceClose.closing(workspace, on: daemon)
                if !offline || hidden { undo?.offer() } // toasts v2: the close goes ahead, so its Undo shows
                let close: @MainActor () async -> ActionWorkFailure? = {
                    let failure = await daemon.failureOnceConnected("close-workspace", waits: offline, while: { services.machines.daemons.contains { $0 === daemon } }) { connection in
                        try await ClosingWorkspaces.shared.refusal()
                        try await WorkspaceClose.close(key, terminals: terminals, on: connection, awaitingReplyOn: daemon)
                    }
                    if failure != nil { undo?.withdraw() }
                    // Wait for the close event before deciding whether its personal group is empty.
                    if failure == nil, let connection = daemon.connection { await daemon.appliedThroughReply(on: connection, after: "close workspace") }
                    if failure == nil, let personalGroup {
                        PersonalGroupLife(machines: services.machines).deleteIfEmpty(personalGroup, failed: { _ in controller?.sidebar.resync() })
                    }
                    if hidden, failure == nil { ClosingWorkspaces.shared.end(id, refused: false, in: nil) } // refused: the effect's `takeBack`
                    return failure
                }
                return !offline ? lanes.run(in: window, close) : hidden ? Task { await close() } : Task { services.registry.refuse(CloudStrings.closeNotConnected(services.machines.machineName(daemon.machineID) ?? daemon.machineID)); return nil }
            },
            // Cancel on a row that left at the press (its store read a prompt while a program ran): the row is
            // listed again, and the window shows it again unless the person moved on meanwhile.
            restore: { hidden in
                guard hidden else { return }
                ClosingWorkspaces.shared.end(id, refused: false, in: nil)
                if shownAtPress, services.workspace(id: id) != nil, let controller, controller.state.workspaceID == selected.afterPress {
                    services.windows.registry.closeSelection.repairing { services.windows.show(workspaceID: id, in: controller.state) } // the close's selection, no gesture
                }
            },
            closeTarget: offline ? nil : (daemon, !workspace.ephemeral, services.machines.reopenCoordinator))
        return flow.effect(id, asks: invocation.asksIfRunning) { ClosingWorkspaces.shared.end(id, refused: true, reason: WorkspaceClose.shownReason($0), in: controller?.window) }
    }

    /// Makes window `id` key and activates the app. A new window still
    /// waiting for its first workspace comes to the front when that shows.
    private static func focusWindow(_ windows: WindowManager, _ id: String) {
        guard windows.ordersWindowsIn, let controller = windows.controller(for: id) else { return }
        if windows.awaitingContent[id] != nil {
            windows.bringToFront(controller)
            WindowActivation.activateApp()
            return
        }
        guard let window = controller.window else { return }
        WindowActivation.show(window, .focus)
        windows.didActivate(controller)
    }

    private static func moveWorkspace(_ services: AppServices, _ invocation: ActionInvocation, by offset: Int) {
        // A person's Move Up/Down on one of several selected rows moves them as one block, as Cmd-Opt-Up/Down does.
        if invocation.origin == .user, let workspace = scope(services, invocation).workspace,
           let sidebar = services.windows.actingWindow(for: workspace.id).flatMap(services.windows.controller(for:))?.sidebar.model,
           case let id = SidebarWorkspaceID(workspace.id), sidebar.actionTargets(for: id).count > 1 {
            sidebar.moveActionTargets(of: id, offset < 0 ? .up : .down)
            return
        }
        if services.machines.local.store.personal.isLoaded { return movePersonalWorkspace(services, invocation, by: offset) }
        if let workspace = scope(services, invocation).workspace, services.windows.active?.sidebar.model.selectableWorkspaces.contains(where: { $0.id.rawValue == workspace.id }) != true, (try? moveBandWorkspace(workspace, services, origin: invocation.origin, { _ in .step(offset) })) == true { return } // pinned, no list row: among Pinned's items
        let store = services.activeDaemon.store
        guard let workspace = scope(services, invocation).workspace, let key = workspace.key,
              let index = store.workspaces.firstIndex(where: { $0 === workspace }) else { return }
        // Up/down among the workspaces its window lists: the daemon index of
        // the neighbor in that window (other windows' workspaces are skipped).
        let members = Set(services.windows.actingWindow(for: workspace.id).map(services.windows.registry.members(of:)) ?? [])
        let visible = store.workspaces.filter { members.isEmpty || members.contains($0.id) }
        guard let position = visible.firstIndex(where: { $0 === workspace }), visible.indices.contains(position + offset),
              let target = store.workspaces.firstIndex(where: { $0 === visible[position + offset] }), target != index else { return }
        let daemon = services.activeDaemon
        Task {
            await daemon.intend("move-workspace", .moveWorkspace(key: key, index: target)) { connection in
                _ = try await connection.moveWorkspace(key, to: target)
            }
        }
    }
}
