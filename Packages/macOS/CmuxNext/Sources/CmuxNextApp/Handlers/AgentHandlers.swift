import AppKit
import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextComputerUse
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextHistory
import CmuxNextHomeEngine
import CmuxNextMacScreen; import CmuxNextPalette
import CmuxNextOnboarding
import CmuxNextSettings
import CmuxNextDictation; import CmuxNextTerminal
import CmuxNextWindowRules
import Observation

/// Agent actions. Fork Conversation (``AgentForkDestination``): an agent chat tab forks through
/// its page (`chat.forkTo`) and opens the fork at the destination (`AgentTabStore.openFork`); a
/// terminal forks the agent session the daemon reports for it (`TabModel.agent`, from
/// `list-agents` state) by its CLI (`claude --resume <session> --fork-session`, `codex fork
/// <session>`) in a new terminal placed by daemon commands. New Agent Chat opens the React acpmux pane in a tab
/// (CmuxNextAgentPane), and Toggle Dictation drives its composer's mic.
/// Start Agent toggles the floating `QuickComposerController` panel.
/// Computer Use Setup and its two grants run `ComputerUseSetup`.
/// Launch Claude/Codex Teams run `AgentTeamsLaunch`. Computer Use
/// focus/stop are typed-unavailable.
enum AgentHandlers {
    /// Point at Element (#24707, ask-5077a4ec48): the menus that place it (the chat page's; native tab, pane, workspace
    /// row, sidebar item) offer it only with Settings > Developer's `developerTools.pointAtElement` on (off by default,
    /// Leo 2026-12-10) and Debug Settings' UI pointer inspector on (PointerInspectorMenuGateTests). Palette, keys, CLI keep it.
    static func gatePointerInspectorMenuRows(in registry: ActionRegistry) {
        ActionTargetVisibility.hide("agentPane.togglePointerInspector", in: registry) { _ in
            !AgentPaneTunables.pointerInspector.value || !DesignSettings.shared.pointAtElementInMenus
        }
    }

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let terminalDictation = TerminalDictation(claims: DictationMicrophoneClaims.shared, makeSession: DictationSession.defaultTerminalSession)
        registry.bind("agentPaneZoomIn", run: { invocation in try setAgentPaneZoom("agentPaneZoomIn", by: AgentPaneZoomSetting.step, context: context, invocation: invocation) })
        registry.bind("agentPaneZoomOut", run: { invocation in try setAgentPaneZoom("agentPaneZoomOut", by: -AgentPaneZoomSetting.step, context: context, invocation: invocation) })
        registry.bind("agentPaneZoomReset", run: { invocation in try resetAgentPaneZoom(context, invocation: invocation) })
        registry.bindEffect("agentPaneReload", effect: { focusedAgentView("agentPaneReload", context, $0)?.reloadForPerson(); return .done })
        // Chief has its own zoom setting. ACP agent chat panes keep `agentPane.zoom`.
        registry.bindEffect("home.zoomIn", requires: nil, effect: { _ in
            try stepChiefZoom(by: ChiefZoomSetting.step, context: context)
            return .done
        })
        registry.bindEffect("home.zoomOut", requires: nil, effect: { _ in
            try stepChiefZoom(by: -ChiefZoomSetting.step, context: context)
            return .done
        })
        registry.bindEffect("home.zoomReset", requires: nil, effect: { _ in
            try resetChiefZoom(context)
            return .done
        })
        registry.bindEffect("palette.forkAgentConversationTo", requires: nil, effect: { invocation in
            guard let (pane, id) = context.scope(invocation).tab, let tab = pane.tab(id),
                  let view = context.services.agentTabs.existingView(tab.id) else {
                throw ActionFailure(message: MiscHandlerStrings.noForkTarget)
            }
            view.chooseForkDestination()
            return .done
        })
        for (id, destination) in forkActions {
            // A new row needs rows on and `rows-v1`, as New Row does: disabled with that reason.
            let gatesOnRows = destination == .row
            registry.bindEffect(id, requires: nil, unavailable: { gatesOnRows ? ColumnHandlers.newRowUnavailableReason(context) : nil }, effect: { invocation in
                try fork(destination, offerDestinations: id == "palette.forkAgentConversation", invocation: invocation, context: context)
                return .done
            })
        }
        // The tab context menu is shared by terminals, agent chats and browser tabs. Keep the
        // fork rows on the shared catalog so both terminal and chat tabs get the same destinations,
        // while leaving ordinary tabs' menus unchanged.
        for (id, _) in forkActions {
            ActionTargetVisibility.hide(id, in: registry) { invocation in
                guard let (pane, tabID) = context.tab(invocation), let tab = pane.tab(tabID) else { return true }
                if context.services.agentTabs.existingView(tab.id) != nil {
                    return context.services.agentTabs.isNewTabPage(tab.id)
                }
                return tab.kind != .pty || tab.agent == nil
            }
        }
        registry.bind("agentActivity.open", run: { _ in context.services.agentActivityPage.open() })
        context.services.pages.register(context.services.macScreenTabs)
        MacScreenActions(pages: context.services.macScreenPages, selectedTab: { context.scope().tab?.id.rawValue },
                         providerKey: { id, machine in
                             if let machine {
                                 guard let daemon = context.services.machines.anyDaemon(machine: machine) else { return nil }
                                 if context.services.pages.storeKey(of: id) != nil { return context.services.pages.storeKey(of: id, in: daemon.store) }
                                 guard context.services.paneController(showingTab: id)?.daemon.machineID == machine else { return nil }
                             }
                             return context.services.pages.storeKey(of: id) ?? id
                         }, open: { record, invocation, byPerson in
                             if let parked = context.parkedPane(invocation) { return context.services.macScreenTabs.open(try record(), parkedIn: parked, byPerson: byPerson) }
                             let pane: PaneController?
                             if let target = context.explicitTarget(invocation, kinds: [.tab]), LocalPageTab.page(of: target.id) != nil { pane = context.paneController(invocation) } else { let focused = try context.pane(invocation); pane = context.explicitTarget(invocation, kinds: [.pane]) != nil ? focused : context.services.windowController(showing: focused)?.content?.pageTabPane(from: focused) ?? focused }  // beside Home's dock, as the sidebar's open
                             guard let pane else { return }
                             context.services.macScreenTabs.open(try record(), in: pane, focus: ActionRunScope.viewChangeAllowed(), byPerson: byPerson)
                         }, refusal: { registry.refuse(thrown: $0) }, listedDevices: { [weak services = context.services] in (await services?.devices.readDevices()?.devices ?? []).compactMap { MacScreenListedDevice(name: $0.name, screenAction: $0.screen?.action, reason: $0.screen?.reason) } }, worker: context.services.cmuxRemote.screenSessionWorker, describeError: RefusalStrings.describe).bind(into: registry, paletteRows: { context.services.palette.sources.extraProviders.append(makeScreenProvider($0)) })
        context.services.cmuxRemoteActions.bind(into: registry)
        AgentSessionWorkspace.bind(into: registry, context: context)
        AgentSessionTab.bind(into: registry, context: context)
        ChiefInspectorHandlers.bind(into: registry, context: context)
        AddHarnessHandler.bind(into: registry, context: context)
        AgentHarnessHandlers.bind(into: registry, context: context)
        GitRepositoryActions(place: { gitPlace(context, $0) }, announce: { BrowserFileImport.toast(context.services, id: "git-repository-action", $0) }).bind(into: registry)
        // The front window's Home, else the Chief directly (HomeChiefActions).
        HomeChiefActions.bind(into: registry, context: context)
        // Start Agent: its key, the palette, the menu and the CLI toggle one floating panel, and so
        // does Start Agent from Any App, its opt-in system-wide key (`app.startAgentGlobalHotKey`).
        // The panel takes the keyboard from the frontmost app, so automation
        // cannot open it unless it asks for focus.
        for id: ActionID in ["palette.quickAgentChat", "palette.startAgentFromAnyApp"] {
            registry.bind(id, run: { invocation in
                guard invocation.allowsViewChange else { return context.refuse(MiscHandlerStrings.quickChatNeedsFocus) }
                guard context.services.agentTabs.canHostChat else { return context.refuse(MiscHandlerStrings.quickChatUnavailable) }
                context.services.quickComposer.toggle()
            })
        }
        // Capture Screenshot to Chat: its key, the palette, and the same key from any app while
        // `app.captureScreenshotGlobalHotKey` is on, into the chat route from other apps.
        context.services.externalOpen.captureToChat.bind(into: registry)
        // A chat tab's Move to Floating Chat (cx-b9qi): the same panel holds its session.
        context.services.agentTabs.moveToFloatingChat = { [weak services = context.services] in services?.quickComposer.moveToFloatingChat(session: $0) ?? false }
        // Computer Use Setup: one model (`ComputerUseSetup`) behind the palette, the CLI, the
        // Settings card and the onboarding step. Every entry opens the guided window; the two grant
        // actions also start that grant's Allow there (System Settings with the drag panel) on the
        // person's own run in this app (never a `focus` request, a page or the socket). An agent's run (`cmux action run palette.computerUse.setup` after a
        // tool call found Computer Use off) only opens the window, without the keys.
        registry.bindEffect("palette.computerUse.setup", effect: { invocation in
            context.services.onboarding.showComputerUse(inFront: invocation.allowsViewChange, byPerson: invocation.isPersonsOwnRun)
            return .done
        })
        registry.bindEffect("palette.computerUse.restart", effect: { _ in
            guard let restart = context.services.onboarding.computerUseSetup.prepareRestart() else { return .done }
            return .applied(ActionConfirmation(send: {
                await restart()
                return nil
            }))
        })
        // Settings › Computer Use › Saved Approvals (the page's own buttons and the CLI): the worker's
        // approvals, through the daemon's `computer-use-approvals` on this verified app's connection.
        for id in ["computerUse.approval.forget", "computerUse.approval.set"] as [ActionID] {
            registry.bindEffect(id, effect: { invocation in
                guard let app = (invocation["appId"] ?? invocation["app_id"])?.stringValue, !app.isEmpty else { return .refused(ComputerUseSessionStrings.noApp) }
                let decision = invocation["decision"]?.stringValue
                if id == "computerUse.approval.set", decision != "always", decision != "never" { return .refused(ComputerUseSessionStrings.noDecision) }
                // SECURITY: Always and Forget widen, so from the page they need the person's own input (``ComputerUseSettings/isPersonOnly(_:)``).
                if invocation.origin == .page, id != "computerUse.approval.set" || decision == "always", !context.services.personInput.backsNow { return .refused(RefusalStrings.personOnlyFromPage) }
                let remote = context.services.cmuxRemote
                // action-wait-allow: the saved approvals live in cmux Remote's Computer Use worker, another process.
                return .waiting(.externalProcess) {
                    do { try await remote.editComputerUseApproval(appID: app, decision: id == "computerUse.approval.set" ? decision : nil) } catch {
                        return ActionWorkFailure(log: String(describing: error), reason: PlainErrorText.words(error))
                    }
                    return nil
                }
            })
        }
        context.services.cmuxRemote.bindApprovalSuggestions(into: registry)
        for (id, pane) in [("palette.computerUse.accessibility", .accessibility), ("palette.computerUse.screenRecording", .screenRecording)]
            as [(ActionID, ComputerUsePermissionPane)] {
            registry.bindEffect(id, effect: { invocation in
                context.services.onboarding.showComputerUse(allowing: pane, inFront: invocation.allowsViewChange, byPerson: invocation.isPersonsOwnRun)
                return .done
            })
        }
        registry.bindAgentPane(customizeRows: { context.services.settings?.snapshot.customizeFromTheApp == true }) { invocation in
            if openOnHost(invocation, context: context) { return }
            openLocalChat(invocation, context: context)
        }
        registry.bindEffect("palette.newAgentChatOn", effect: { invocation in
            guard invocation["host"] != nil else { return .refused(WorkspaceVerbStrings.noMachine) }
            _ = registry.perform("palette.newAgentChat", invocation: invocation)
            return .done
        })
        registry.bindEffect("palette.newCloudChat", effect: { invocation in
            openLocalChat(invocation, context: context)
            return .done
        })
        registry.bindAgentPaneSessionInfo { invocation in
            focusedAgentView(.toggleSessionInfo, context, invocation)?.toggleSessionInfo()
        }
        // Read only: no refusal while the palette asks whether a row is enabled, or on. The New Tab page runs none of the chat's controls.
        registry.bindAgentPageCommands(available: { invocation in chatView(context, invocation).map { $0.model.newTab == nil ? $0.model.pageCommands : [] } },
                                       state: { chatView(context).flatMap { $0.model.newTab == nil ? $0.model.header?.shown?() : nil } }, run: { command, invocation in
            focusedAgentView(ActionID(command), context, invocation)?.run(command)
        })
        registry.bindAgentPaneInspector { invocation in
            guard let pane = context.scope(invocation).pane else { return context.refuse(MiscHandlerStrings.noPane) }
            guard let key = pane.currentTabKey, let view = context.services.agentTabs.existingView(key) else {
                return context.refuse(MiscHandlerStrings.noAgentPane)
            }
            view.toggleInspector()
        }
        registry.bind(.stopTurn, run: { invocation in
            guard let view = invocation.target.flatMap({ $0.kind == .tab ? context.services.agentTabs.existingView($0.id, machine: invocation.targetMachineID) : nil }) ?? focusedAgentView(.stopTurn, context, invocation) else { return } // a tab target's chat, shown or not (the sidebar drive indicator)
            view.stopTurn()
        })
        registry.bind("agentPane.togglePointerInspector", unavailable: {
            AgentPaneTunables.pointerInspector.value ? nil :
                "Point at Element is off. Turn on UI pointer inspector in Debug Settings."
        }, run: { invocation in
            // Palette, keyboard and the CLI keep the existing toggle contract.
            // A right-click menu's run starts on what was right-clicked: the chat page's element, or the native
            // tab, pane, workspace row or sidebar item the menu belongs to.
            if invocation.target == nil {
                context.services.uiInspector.toggle()
            } else {
                context.services.uiInspector.inspectFromContextMenu(menu: invocation.menuContext, target: invocation.target)
            }
        })
        gatePointerInspectorMenuRows(in: registry)
        registry.bindEffect(.fileOpen, effect: { invocation in
            // `--machine`: that machine's file in a page here, read there (`MachineFileOpener`).
            if let machine = invocation["machine"]?.targetValue?.id ?? invocation["machine"]?.stringValue {
                // The page refuses a relative path or a preview-only kind (`FilePageOpener`); a place but a tab is refused here.
                let path = invocation["path"]?.stringValue ?? "", place = invocation["where"]?.stringValue ?? AgentPaneFileTarget.tab.rawValue
                guard place == AgentPaneFileTarget.tab.rawValue else { return .refused(MiscHandlerStrings.invalidPlace(place)) }
                let asText = invocation["asText"]?.boolValue ?? (invocation["asText"]?.stringValue == "true"), services = context.services
                // action-wait-allow: the page needs that machine's session, which a joined Mac's dial opens over the network first.
                return .waiting(.network) {
                    switch await MachineRowActions.fileOpener(services).pane(machine: machine) {
                    case .failure(let refusal): ActionWorkFailure(refusal.message ?? MiscHandlerStrings.noPane)
                    case .success(let pane): services.viewers.openFile(URL(fileURLWithPath: path), on: pane.daemon, from: pane, userChose: false, asText: asText).map { ActionWorkFailure($0) }
                    }
                }
            }
            do {
                try openFile(invocation, context: context)
                return .done
            } catch {
                return .refused(ViewerService.reason(error))
            }
        })
        // The composer's mic (CmuxNextAgentPane). Held from the keyboard, it
        // is push-to-talk. Outside an agent chat it stops a session still running in one. Offered
        // only with a terminal or chat in front or a dictation to stop; elsewhere its key does nothing.
        registry.bind("palette.toggleDictation", unavailable: { [weak registry] in
            if case .terminal = context.scope().pane?.currentContent { return nil }
            let runs = selectedChat(context) != nil || terminalDictation.isActive || registry?.action(for: "palette.toggleDictation")?.paletteState?() == true
            return runs ? nil : MiscHandlerStrings.noAgentChat
        }, invoke: { invocation in
            if let (pane, content) = context.visibleContent(invocation), case .terminal(let entry) = content {
                guard let tabID = pane.stripModel.selectedID?.rawValue,
                      let tab = pane.pane.tabs.first(where: { $0.id == tabID }) else { return }
                let surface = tab.surface, daemon = context.services.daemon(for: pane.pane)
                terminalDictation.toggle(host: entry.session.view) { text in daemon.send("dictation") { try await $0.send(surface, text: text, paste: true) } }
                return
            }
            if terminalDictation.stopIfActive() { return }
            guard let view = selectedChat(context, invocation) else { AgentPaneView.stopDictation(); return }
            view.toggleDictation(byPerson: invocation.isPersonsOwnRun)
        })
        // Its palette row says whether the dictation a run would end listens (read only, no refusal).
        registry.setDictationPaletteState(focusedTerminal: { if case .terminal = context.scope().pane?.currentContent { true } else { false } },
                                          terminalListening: { terminalDictation.isActive }, focusedChat: { selectedChat(context) })
        // Stop Reading Aloud: the app's one voice (AgentPaneReadAloud), from any window, chat or none.
        registry.bindEffect("agentPane.stopReadingAloud", requires: nil, effect: { _ in
            context.services.agentTabs.readAloud.stop() ? .done : .refused(MiscHandlerStrings.nothingReadAloud)
        })
        // Search Agent Chats (decision K1): the command palette's chats page, from anywhere.
        context.services.palette.sources.actionPages["agentPane.searchChats"] = { [weak services = context.services] in
            services.map { AgentChatsPalettePage(services: $0).page() }
        }
        registry.bind("agentPane.searchChats", run: { invocation in
            let services = context.services
            services.palette.show(page: AgentChatsPalettePage(services: services, replacing: AgentChatsPalettePage.replacedTab(invocation, services: services)).page(),
                                          relativeTo: context.activeWindow?.window)
        })
        // The permission rows and their page commands (cmux-window-rules `chat::agent::tables`).
        for row in WindowRules.chatAgentTables?.permissionCommands ?? [] {
            let command = row.command
            registry.bind(ActionID(rawValue: row.action), run: { invocation in
                guard let view = selectedChat(context, invocation) else { return context.registry.refuse(.noChat, ActionID(rawValue: row.action)) }
                view.runPermissionAction(command, byPerson: invocation.origin == .user)
            })
        }
        // Previous and Next Turn and Bookmarked Prompt step the agent chat's transcript (cx-f7c).
        for step in AgentTranscriptStep.allCases {
            registry.bind(ActionID(rawValue: step.actionID), run: { invocation in
                guard let view = selectedChat(context, invocation) else { return context.registry.refuse(.noChat, ActionID(rawValue: step.actionID)) }
                view.step(step)
            })
        }
        // Continue In… is a user-facing chooser. Headless callers use the
        // acpmux-owned CLI operation, so automation cannot open this UI unless
        // it explicitly requests focus.
        registry.bind("agentPane.continueIn", run: { invocation in
            guard invocation.allowsViewChange else {
                return context.refuse(MiscHandlerStrings.continueInNeedsFocus)
            }
            guard let view = selectedChat(context, invocation) else { return context.registry.refuse(.noChat, "agentPane.continueIn") }
            view.showContinueIn()
        })
        // The focused chat's page takes the keyboard, then opens the model picker, file search, `/btw`'s side-question composer or a composer
        // bar control (AgentComposerControl; the person's own Toggle Plan Mode key is its mode switch's gesture). The gate is published live from Debug Settings.
        let keyboardCommands: [(ActionID, () -> String, (AgentPaneView, ActionInvocation) -> Void)] = [
            ("agentPane.switchModel", { MiscHandlerStrings.switchModelNeedsFocus }, { view, _ in view.showModelPicker() }),
            ("agentPane.searchFiles", { MiscHandlerStrings.pickerNeedsFocus }, { view, _ in view.showFileSearch() }),
            ("agentPane.sideQuestion", { MiscHandlerStrings.sideQuestionNeedsFocus }, { view, _ in view.askSideQuestion() }),
        ] + AgentComposerControl.allCases.map { control -> (ActionID, () -> String, (AgentPaneView, ActionInvocation) -> Void) in (control.actionID, { MiscHandlerStrings.pickerNeedsFocus }, { $0.showComposerControl(control, byPerson: $1.isPersonsOwnRun, event: context.services.inputDispatch.event) }) }
        for (id, needsFocus, run) in keyboardCommands {
            registry.bind(id, run: { invocation in
                guard invocation.allowsViewChange else { return context.refuse(needsFocus()) }
                guard let view = selectedChat(context, invocation) else { return context.registry.refuse(.noChat, id) }
                run(view, invocation)
            })
        }
        registry.bind("agentPane.createCheckpoint", run: { invocation in
            guard invocation.allowsViewChange else {
                return context.refuse(MiscHandlerStrings.checkpointNeedsFocus)
            }
            guard let view = selectedChat(context, invocation), view.model.checkpointAvailable else {
                return context.registry.refuse(selectedChat(context, invocation) == nil ? .noChat : .notStarted, "agentPane.createCheckpoint")
            }
            view.showCreateCheckpoint()
        })
        // Commit and Push run the changes view's own path. Headless callers
        // use the session host's `cmux git commit|push` instead.
        for (id, action) in [("agentPane.git.commit", AgentPaneGitAction.commit), ("agentPane.git.push", .push)] as [(ActionID, AgentPaneGitAction)] {
            registry.bind(id, run: { invocation in
                guard invocation.allowsViewChange else {
                    return context.refuse(MiscHandlerStrings.gitWriteNeedsFocus)
                }
                guard let view = selectedChat(context, invocation) else { return context.registry.refuse(.noChat, id) }
                view.runGitAction(action)
            })
        }
        TerminalChatHandler.bind(into: registry, context: context)
        AgentShareActions(host: context.services).bind(into: registry)
        AgentTeamsLaunch.bind(into: registry, context: context)
        let services = context.services
        ComputerUseHandlers.bind(
            into: registry,
            sessions: CmuxRemoteComputerUseSessions(remote: services.cmuxRemote, ready: { [weak services] in
                let now = services?.onboarding.computerUseSetup.phase ?? .off
                guard now == .ready || now == .starting else { throw ComputerUseSessionError.notRunning(ComputerUseSessionStrings.notRunning(now)) }
            }, refused: { ComputerUseSessionError.failed(ComputerUseSessionStrings.hostRefused("\($0)")) }),
            focus: AppComputerUseFocus(services: services))
    }

    /// The invocation's tab folder and its machine's git link (GitRepositoryActions).
    static func gitPlace(_ context: AppActionContext, _ invocation: ActionInvocation) -> GitRepositoryActions.Place? {
        guard let tab = context.scope(invocation).tab, let cwd = tab.pane.tab(tab.id)?.cwd else { return nil }
        return GitRepositoryActions.Place(link: context.services.agentGit.link(for: tab.pane.daemon), cwd: cwd, tab: ActionTargetRef(kind: .tab, id: tab.id.rawValue), machineID: tab.pane.daemon.machineID)
    }

    private static let agentPaneZoomPath = AgentPaneZoomSetting.configPath
    private static let chiefZoomPath = ChiefZoomSetting.configPath

    private static func focusedAgentView(_ id: ActionID, _ context: AppActionContext, _ invocation: ActionInvocation) -> AgentPaneView? {
        chatView(context, invocation) ?? context.registry.refuse(.noChat, id)
    }

    /// The agent chat of the invocation's tab, else its pane's selected tab; nil (no refusal) when it is none.
    private static func chatView(_ context: AppActionContext, _ invocation: ActionInvocation = ActionInvocation()) -> AgentPaneView? {
        let scope = context.scope(invocation)
        return scope.pane.flatMap { scope.tab?.id.rawValue ?? $0.currentTabKey }.flatMap { context.services.agentTabs.existingView($0) }
    }

    /// The agent chat its pane's selected tab shows; nil (no refusal) when it is none.
    private static func selectedChat(_ context: AppActionContext, _ invocation: ActionInvocation = ActionInvocation()) -> AgentPaneView? {
        context.scope(invocation).pane?.currentTabKey.flatMap { context.services.agentTabs.existingView($0) }
    }

    private static func setAgentPaneZoom(_ id: ActionID, by delta: Double, context: AppActionContext, invocation: ActionInvocation) throws {
        try AppearanceHandlers.requireUnmanaged(agentPaneZoomPath, context)
        guard let view = focusedAgentView(id, context, invocation) else { return }
        view.zoom = try stepAgentPaneZoom(by: delta, context: context)
    }

    private static func resetAgentPaneZoom(_ context: AppActionContext, invocation: ActionInvocation) throws {
        try AppearanceHandlers.requireUnmanaged(agentPaneZoomPath, context)
        guard let view = focusedAgentView("agentPaneZoomReset", context, invocation) else { return }
        try resetAgentPaneZoom(context)
        view.zoom = AgentPaneZoomSetting.fallback
    }

    private static func stepChiefZoom(by delta: Double, context: AppActionContext) throws -> Double {
        try AppearanceHandlers.requireUnmanaged(chiefZoomPath, context)
        let current = context.services.settings.map { $0.snapshot.chiefZoom } ?? Double(context.design.chiefZoom)
        let next = min(max(current + delta, ChiefZoomSetting.range.lowerBound), ChiefZoomSetting.range.upperBound)
        context.design.chiefZoom = CGFloat(next)
        context.writeSetting("set Chief zoom", chiefZoomPath, .number(next), reloadOnFailure: true)
        SurfaceZoomIndicator.show(percent: Int((next * 100).rounded()), in: context.services.windows.active?.window)
        return next
    }

    /// Steps `agentPane.zoom` by `delta` (clamped), live and in cmux.json, and shows the percent: the new zoom.
    @discardableResult
    private static func stepAgentPaneZoom(by delta: Double, context: AppActionContext) throws -> Double {
        try AppearanceHandlers.requireUnmanaged(agentPaneZoomPath, context)
        let current = context.services.settings.map { $0.snapshot.agentPaneZoom } ?? Double(context.design.agentPaneZoom)
        // The step and its clamp are cmux-window-rules `chat::agent::zoom`; no answer leaves the zoom as it is.
        guard let step = WindowRules().chatZoom(current: current, delta: delta, range: AgentPaneZoomSetting.range) else { return current }
        context.design.agentPaneZoom = CGFloat(step.zoom)
        context.writeSetting("set agent chat zoom", agentPaneZoomPath, .number(step.zoom), reloadOnFailure: true)
        SurfaceZoomIndicator.show(percent: step.percent, in: context.services.windows.active?.window)
        return step.zoom
    }

    /// `agentPane.zoom` back to 100%, live and in cmux.json.
    private static func resetAgentPaneZoom(_ context: AppActionContext) throws {
        try AppearanceHandlers.requireUnmanaged(agentPaneZoomPath, context)
        context.design.agentPaneZoom = CGFloat(AgentPaneZoomSetting.fallback)
        context.writeSetting("reset agent chat zoom", agentPaneZoomPath, nil, reloadOnFailure: true)
        SurfaceZoomIndicator.show(percent: 100, in: context.services.windows.active?.window)
    }

    private static func resetChiefZoom(_ context: AppActionContext) throws {
        try AppearanceHandlers.requireUnmanaged(chiefZoomPath, context)
        context.design.chiefZoom = CGFloat(ChiefZoomSetting.fallback)
        context.writeSetting("reset Chief zoom", chiefZoomPath, nil, reloadOnFailure: true)
        SurfaceZoomIndicator.show(percent: 100, in: context.services.windows.active?.window)
    }

    static func openNewAgentChat(in pane: PaneController, invocation: ActionInvocation, context: AppActionContext) {
        let placed = !(invocation.origin == .user && invocation.target?.kind == .pane && pane.plusChatIsTab) // the + menu: a tab here
        // Preserve Cmd-I exactly when no optional argument was supplied. Explicit CLI/MCP
        // arguments use the same seed consumed by the palette and the page handshake.
        guard !invocation.arguments.isEmpty else {
            pane.newAgentTab(placed: placed)
            return
        }
        let requested = seed(for: invocation)
        // An explicit peer never inherits a path or draft from this Mac. Local argument-only
        // invocations override just the supplied values and keep the existing inheritance.
        guard requested.host == nil else {
            _ = pane.openAgentTab(seed: AgentPaneSeedSource(requested), placed: placed)
            return
        }
        let inherited = pane.agentSeedFromSelectedTab()
        _ = pane.openAgentTab(seed: AgentPaneSeedSource {
            var seed = await inherited?.peek() ?? AgentPaneSeed()
            seed.cwd = requested.cwd ?? seed.cwd
            seed.harness = requested.harness ?? seed.harness
            (seed.model, seed.draft) = (requested.model ?? seed.model, requested.draft ?? seed.draft)
            return seed
        }, placed: placed)
    }

    static func seed(for invocation: ActionInvocation) -> AgentPaneSeed {
        let host = invocation["host"]?.targetValue?.id ?? invocation["host"]?.stringValue
        return AgentPaneSeed(cwd: invocation["cwd"]?.stringValue, draft: invocation["draft"]?.stringValue,
                      harness: invocation["harness"]?.stringValue,
                      model: invocation["model"]?.stringValue,
                      host: host == MachineRegistry.localID ? nil : host)
    }

    /// Fork Conversation's actions, in the palette step's order (the default destination first).
    static let forkActions: [(ActionID, AgentForkDestination)] = [("palette.forkAgentConversation", .default)]
        + AgentForkDestination.allCases.map { ($0.actionID, $0) }

    /// The destination fork action `id` opens at, or nil for another action.
    static func destination(of id: ActionID) -> AgentForkDestination? {
        forkActions.first { $0.0 == id }?.1
    }

    /// How the terminal agent `status` forks: by the harness's own session id (a hook's
    /// `agent_session_id`; its `session` is only a label).
    static func terminalFork(_ status: AgentStatus?) -> TerminalAgentFork {
        .route(agent: status?.agent, session: status?.harnessSessionID)
    }

    /// Resolves a terminal's current agent from the daemon roster as well as the tab mirror.
    /// A forked terminal can receive its hook report before the tab's cached `agent` field is
    /// patched, especially when the fork itself was created in a fresh split. The roster is keyed
    /// by the terminal resource and therefore keeps nested forks discoverable too.
    static func terminalFork(_ tab: TabModel, daemon: DaemonStore) -> TerminalAgentFork {
        terminalFork(daemon.agents.status(for: tab) ?? tab.agent)
    }

    private static func fork(_ destination: AgentForkDestination, offerDestinations: Bool, invocation: ActionInvocation, context: AppActionContext) throws {
        guard let (pane, id) = context.scope(invocation).tab, let tab = pane.tab(id) else {
            throw ActionFailure(message: MiscHandlerStrings.noForkTarget)
        }
        // An agent chat (a Home chat, a subagent chat, a chat on another machine): its page forks
        // through acpmux and the app opens the fork at the destination.
        if let view = context.services.agentTabs.existingView(tab.id) {
            guard !context.services.agentTabs.isNewTabPage(tab.id) else { throw ActionFailure(message: MiscHandlerStrings.noForkTarget) }
            view.forkConversation(to: destination, offerDestinations: offerDestinations)
            return
        }
        guard tab.kind == .pty else { throw ActionFailure(message: MiscHandlerStrings.noForkTarget) }
        // The terminal's agent forks by its own CLI, or through acpmux when its CLI has none (Muse).
        let route = terminalFork(tab, daemon: pane.daemon.store)
        let environment: AcpmuxEnvironment?
        switch route {
        case .noSession: throw ActionFailure(message: MiscHandlerStrings.noAgentSession)
        case .unsupported: throw ActionFailure(message: MiscHandlerStrings.forkTerminalAgents)
        case .command: environment = nil
        case .acp:
            guard let own = QuitAgents.environment(context.services) else { throw ActionFailure(message: MiscHandlerStrings.forkTerminalAgents) }
            environment = own
        }
        let connection = try context.requireConnection()
        let handle = pane.pane.handle
        let rowHeight = pane.workspace?.layoutModel.newRowHeight(below: pane.layoutPaneID) ?? 1000
        let targetSize = paneForkTerminalSize(pane, destination: TerminalForkPlacement(destination), rowHeight: rowHeight)
        let options = SpawnOptions(cwd: tab.cwd, size: targetSize, workspace: context.services.workspaceKey(of: pane.pane))
        let cwd = tab.cwd
        let logger = context.daemon.logger
        let refusals = context.services.refusalHUD, windows = context.services.windows
        let repair = context.services.emptyWorkspaces
        // A fork into a new workspace is placed like Cmd-N: in the current group (cx-caoh).
        let key = destination == .workspace || destination == .window ? NewWorkspacePlacements.placedKey(in: windows) : WorkspaceKey.generate()
        Task {
            do {
                // The shell line first: an acpmux fork that fails opens no empty terminal.
                let line: String
                switch route {
                case let .command(command): line = command + "\n"
                case let .acp(harness, session):
                    guard let environment else { return }
                    let forked = try await environment.forkChat(harness: harness, agentSessionId: session, cwd: cwd)
                    guard let resume = TerminalAgentFork.resumeLine(harness: harness, session: forked) else { return }
                    line = resume + "\n"
                case .noSession, .unsupported: return
                }
                let surface: SurfaceID?
                var workspace: WorkspaceKey?
                let store = pane.daemon.store
                switch TerminalForkPlacement(destination) {
                case let .split(down, swap):
                    let target = try await store.daemonTarget(handle)
                    surface = try await connection.split(target, direction: down ? .down : .right, options: options).surface
                    // A split always opens right/below; swap to put the fork first.
                    if swap { try await connection.swapPane(target, with: .direction(down ? .down : .right)) }
                case let .column(left):
                    surface = try await connection.newColumn(beside: try await store.daemonTarget(handle), left: left, options: options).surface
                case .row:
                    surface = try await RowCommands(connection).newRow(below: try await store.daemonTarget(handle), height: rowHeight, options: options).surface
                case .tab:
                    surface = try await connection.newTab(in: try await store.daemonTarget(handle), options: options).surface
                case .workspace:
                    workspace = key
                    surface = try await WorkspaceCreation.create(key, name: nil, on: connection, repair: repair) { created in
                        try await WorkspaceCreation.firstTerminal(in: created, cwd: options.cwd, size: options.size, on: connection).surface
                    }
                }
                if let surface { try await connection.send(surface, text: line) }
                if let workspace {
                    context.window(showing: workspace.rawValue)
                    // A new window: the fork's new workspace moves there, as Move Workspace to New Window moves one.
                    if destination == .window {
                        _ = context.registry.perform("moveWorkspaceToNewWindow", invocation: ActionInvocation(target: ActionTargetRef(kind: .workspace, id: workspace.rawValue), origin: .user))
                    }
                }
            } catch {
                logger.error("fork-agent-conversation failed: \(String(describing: error), privacy: .public)")
                // The person asked for a fork: say why there is none (acpmux's reason). A pane still opening was shown
                // already where the request was refused (`DaemonConnection.observePaneNotReady`), once.
                if (error as? PaneNotReady)?.shown != true {
                    refusals.show(error is PaneNotReady ? MiscHandlerStrings.paneNotReady : error.localizedDescription, in: windows.active?.window)
                }
            }
        }
    }

    /// Open File: the agent pane's changed files, the palette and `cmux file open`.
    /// The file is checked first (`AgentPaneFileOpening`); a tab opens in the
    /// invocation's pane, else the focused one.
    private static func openFile(_ invocation: ActionInvocation, context: AppActionContext) throws {
        let path = invocation["path"]?.stringValue ?? ""
        // The place and the path checks are cmux-window-rules `chat::agent::file_place` and `file_check`: no path
        // opens the cmux picker (R89); a place outside the catalog's is refused, not ignored; the editor needs no
        // pane when none is named or focused (no window open), so the file is this Mac's. A path named in a Cloud
        // pane belongs to that machine, so a local editor is refused there.
        let rules = WindowRules()
        let place = rules.chatFilePlace(path: path, place: invocation["where"]?.stringValue, namesPane: context.namesPane(invocation),
                                        hasFocusedPane: context.services.windows.active?.focusedPane != nil)
        let target: AgentPaneFileTarget, paneless: Bool
        switch place {
        case .picker?: return try ViewerHandlers.openFilePicker(invocation, context: context)
        case .invalidPlace(let place)?: throw ActionFailure(message: MiscHandlerStrings.invalidPlace(place))
        case .open(let name, let opensPaneless)?:
            guard let named = AgentPaneFileTarget(rawValue: name) else { throw ActionFailure(message: MiscHandlerStrings.invalidPlace(name)) }
            target = named
            paneless = opensPaneless
        case nil: throw ActionFailure(message: MiscHandlerStrings.fileNotFound(path))
        }
        // Open as Text applies on the file's machine, including Cloud Markdown.
        let asText = invocation["asText"]?.boolValue ?? (invocation["asText"]?.stringValue == "true")
        // `cmux open` run from an agent chat: a quote or annotation from the file's viewer goes back to that chat, also off screen.
        if target == .tab, let session = invocation.callerAgentSession, let chat = context.services.agentTabs.tab(showing: session), let url = AgentPaneFileOpen.resolve(path) {
            context.services.chatQuoteOpeners.noteOpened(url, byAgentTab: chat)
        }
        // A pane no window shows (an agent's workspace off screen): a tab there, the view unchanged (user, 2026-11-18).
        if !paneless, target == .tab, let parked = context.parkedPane(invocation) {
            if let reason = context.services.viewers.openFile(URL(fileURLWithPath: path), parkedIn: parked, userChose: invocation.origin == .user,
                                                              asText: asText) { throw ActionFailure(message: reason) }
            return
        }
        let pane = paneless ? nil : context.paneController(invocation)
        guard paneless || pane != nil else { return }
        if let pane, let remoteDaemon = try context.services.machines.remoteFileDaemon(for: ViewerHandlers.targetedTab(in: pane, invocation: invocation, context: context), listedOn: pane.daemon, tabs: context.services.agentTabs) {
            let url = URL(fileURLWithPath: path)
            switch rules.chatFileCheck(path: path, target: target.rawValue, remote: true) {
            case .some(nil): break
            case .some(.remotePreview?): throw ActionFailure(message: RemoteFilePageFiles.remotePreview(url.lastPathComponent))
            case .some(.notAbsolute?), nil: throw ActionFailure(message: MiscHandlerStrings.pathNotAbsolute(path))
            }
            if let reason = context.services.viewers.openFile(url, on: remoteDaemon, from: pane, userChose: invocation.origin == .user, asText: asText) {
                throw ActionFailure(message: reason)
            }
            return
        }
        // A tab is the file pages (diff-host S6, S7) or, for HTML and SVG, a browser tab that
        // renders the page (u18051); Open as Text and Edit Source show its source.
        if target == .tab, let pane {
            guard case .some(nil) = rules.chatFileCheck(path: path, target: target.rawValue, remote: false) else {
                throw ActionFailure(message: MiscHandlerStrings.pathNotAbsolute(path))
            }
            guard let url = AgentPaneFileOpen.resolve(path) else { throw ActionFailure(message: MiscHandlerStrings.fileNotFound(path)) }
            if let reason = context.services.viewers.openFile(url, on: nil, from: pane, userChose: invocation.origin == .user, asText: asText) { throw ActionFailure(message: reason) }
            return
        }
        let opening: AgentPaneFileOpening
        do {
            opening = try AgentPaneFileOpening.plan(path: path, target: target, editor: { context.services.editorApps.application() })
        } catch AgentPaneFileRefusal.relativePath {
            throw ActionFailure(message: MiscHandlerStrings.pathNotAbsolute(path))
        } catch AgentPaneFileRefusal.notInTab {
            throw ActionFailure(message: MiscHandlerStrings.fileNotInTab(path))
        } catch AgentPaneFileRefusal.noEditor {
            throw ActionFailure(message: MiscHandlerStrings.noEditor)
        } catch {
            throw ActionFailure(message: MiscHandlerStrings.fileNotFound(path))
        }
        context.services.editorApps.open(opening, line: invocation.editorLine)
    }
    private static func makeScreenProvider(_ spec: MacScreenPaletteProviderSpec) -> AsyncPaletteProvider { AsyncPaletteProvider(id: spec.id, showsItemsForEmptyQuery: spec.showsItemsForEmptyQuery) { spec.loadRows().map { r in PaletteItem(id: r.id, title: r.title, symbol: r.symbol, keywords: r.keywords, primary: PaletteCommand(id: "open", title: r.primaryTitle, symbol: "return", effect: .perform(r.perform)), frecencyKey: r.frecencyKey) } } }
}
