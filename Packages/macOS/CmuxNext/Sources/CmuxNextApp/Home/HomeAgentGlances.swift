import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextHome
import CmuxNextHomeModel
import CmuxNextIcons
import CmuxNextTabs
import CmuxNextSidebar

/// The user's agents for Home's first-run glance, read from the app's mirror.
struct HomeAgentGlances {
    let services: AppServices

    /// One workspace's agents for the empty Chief conversation's glance (`HomeFirstRunView`): agent chat tabs, and
    /// terminals whose agent reported through a hook while the terminal lives. A chat still on its New Tab page is not
    /// an agent yet. Title and status come from `TabItemMapping`, the strip's own mapping, so Home says what it shows.
    func glances(in workspace: WorkspaceModel) -> [HomeAgentGlance] {
        workspace.screens.flatMap(\.panes).flatMap(\.tabs).compactMap { tab -> HomeAgentGlance? in
            let isChat = tab.agentSession != nil
            guard isChat ? !RestoredNewTabPages.shows(tab, in: services.agentTabs) : tab.agent != nil && !tab.dead else { return nil }
            let glance = TabItemMapping.shared.glance(tab, fallbackTitle: isChat ? AgentChatTabTitle.untitled(tab.agentSession, workspaceName: AgentChatTabTitle.workspaceName(workspace)) : Strings.untitledTerminal)
            let status = glanceStatus(glance.status, working: StatusMapping.shared.isWorking(tabs: [tab]))
            return HomeAgentGlance(id: tab.id, title: glance.title, icon: isChat ? .agentChat : .terminal, status: status, indicator: glance.indicator, indicatorStyle: glance.style)
        }
    }

    /// The strip's status of an agent's tab as the glance's word: waiting
    /// on the user, an unseen failure or finished turn, else working or idle.
    func glanceStatus(_ status: TabStatus, working: Bool) -> HomeAgentGlance.Status {
        switch status {
        case .needsInput: .needsYou
        case .failure: .failed
        case .success: .done
        case .none: working ? .working : .idle
        }
    }
}
