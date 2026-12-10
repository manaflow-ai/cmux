import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextFloating

extension AppServices {
    /// The inherited seed for a fresh Start Agent from Any App launcher, sharing
    /// `NewTabPage.startAs`, `NewTabPageMachine`, and `NewTabChoiceMemory` with
    /// Cmd-N, Cmd-D, and Cmd-Shift-D.
    func quickComposerSeed() -> AgentPaneSeed {
        let focusedPane = windows.active?.focusedPane
        let startAs = NewTabPage.startAs(from: focusedPane)
        let focusedFolder = focusedPane.map { NewTabPageMachine(self, selected: $0.selectedTab, pane: $0).cwd } ?? nil
        return QuickComposerSeed.resolve(
            startAs: startAs,
            focusedFolder: focusedFolder,
            focusedIsLocal: focusedPane?.daemon.isLocal ?? true,
            startedProject: newTabChoices.startedProject,
            cloudStartedProject: newTabChoices.cloudStartedProject,
            lastAgent: newTabChoices.agent,
            lastPicks: newTabChoices.picks,
            agentHomes: AgentTabStore.agentHomes
        )
    }

    /// Start Agent's chat is a standalone agent page in its compact layout
    /// (`surface: "quick"`). It inherits the active or last-used folder and
    /// chat settings like Cmd-N / Cmd-D / Cmd-Shift-D, and its folder picker
    /// lists the New Tab page's recent projects. Started with Return it goes
    /// to the sidebar in a new workspace, in the background; with ⌘Return it
    /// opens as a tab in the focused pane of the frontmost main window.
    func makeQuickComposer() -> QuickComposerController {
        QuickComposerController(
            makeChat: { [weak self] session in
                guard let self, self.agentTabs.canHostChat else { return nil }
                let seed = session == nil ? self.quickComposerSeed() : AgentPaneSeed(surface: .quick)
                guard let chat = self.agentTabs.standaloneView(seed: seed, session: session) else { return nil }
                let projects = NewTabPage.handler(self, cwd: seed.cwd) { _, _ in }
                chat.model.onListProjects = { query in await projects.listProjects(query) }
                chat.model.onBrowseProject = { await projects.browseProject() }
                chat.model.onRememberNewTab = { pick in projects.remember(pick) }
                chat.model.cloudPick = { [weak self] in self?.newTabChoices.cloudStartedProject }
                chat.model.cloudAgentPick = { [weak self] in self?.newTabChoices.cloudAgent }
                chat.model.newChatModes = { [weak self] in self?.newTabChoices.newChatModes }
                chat.model.addedRepos = { [weak self] in self?.newTabChoices.addedRepos }
                return chat
            },
            makeWindow: { QuickComposerPanel() },
            openInWindow: { [weak self] session in self?.openQuickChat(session: session) ?? false },
            startInBackground: { [weak self] start in await self?.startQuickChatInBackground(start) ?? false },
            floating: { QuickComposerTunables.floatingChat.value },
            context: { [weak self] in await FloatingChatContext.focused(in: self) },
            currentSeed: { [weak self] in self?.quickComposerSeed() ?? AgentPaneSeed(surface: .quick) }
        )
    }

    /// The same placement as New Agent Chat: the focused pane of the active
    /// window. The user asked to go there, so the window comes forward and
    /// cmux activates. False when no window has a focused pane: a window is
    /// reopened, and the chat stays in the panel until it can move.
    private func openQuickChat(session: String?) -> Bool {
        guard let controller = windows.active, let pane = controller.focusedPane, let window = controller.window else {
            windows.reopenOrCreateWindow()
            return false
        }
        pane.openAgentTab(session: session)
        WindowActivation.show(window, .focus)
        return true
    }

    /// A new workspace in the sidebar whose selected tab is the started chat
    /// (`agent.openSessionWorkspace`'s path): nothing takes focus or
    /// switches workspaces. False when the daemon is offline or the
    /// workspace or its tab could not be made.
    private func startQuickChatInBackground(_ start: AgentPaneQuickStart) async -> Bool {
        let work: ActionWork
        do {
            work = try AgentSessionWorkspace.open(session: start.sessionId, name: start.name, cwd: start.cwd, services: self)
        } catch {
            daemon.logger.error("start agent: background start refused: \(String(describing: error), privacy: .public)")
            return false
        }
        registry.track(work)
        if let failure = await work.value {
            daemon.logger.error("start agent: background start failed: \(failure.message, privacy: .public)")
            return false
        }
        return true
    }
}
