import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextFloating

extension AppServices {
    /// Start Agent's chat is a standalone agent page in its compact layout
    /// (`surface: "quick"`). Its folder picker lists the New Tab page's
    /// recent projects. Started with Return it goes to the sidebar in a new
    /// workspace, in the background; with ⌘Return it opens as a tab in the
    /// focused pane of the frontmost main window.
    func makeQuickComposer() -> QuickComposerController {
        QuickComposerController(
            makeChat: { [weak self] session in
                guard let self, self.agentTabs.canHostChat,
                      let chat = self.agentTabs.standaloneView(seed: AgentPaneSeed(surface: .quick), session: session) else { return nil }
                let projects = NewTabPage.handler(self, cwd: nil) { _, _ in }
                chat.model.onListProjects = { query in await projects.listProjects(query) }
                return chat
            },
            makeWindow: { QuickComposerPanel() },
            openInWindow: { [weak self] session in self?.openQuickChat(session: session) ?? false },
            startInBackground: { [weak self] start in await self?.startQuickChatInBackground(start) ?? false }, context: { [weak self] in await FloatingChatContext.focused(in: self) }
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

    /// Use the key reserved for this chat's private folder. If placement fails the
    /// panel keeps the chat. A successful placement never takes focus.
    private func startQuickChatInBackground(_ start: AgentPaneQuickStart) async -> Bool {
        let work: ActionWork
        do {
            work = try AgentSessionWorkspace.open(session: start.sessionId, name: start.name, key: quickComposer.chat?.model.startFolders.quickWorkspaceKey ?? .generate(), cwd: start.cwd, services: self)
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
