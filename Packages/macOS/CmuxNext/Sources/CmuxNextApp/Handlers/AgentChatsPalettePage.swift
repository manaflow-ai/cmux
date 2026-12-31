import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextAgentPane
import CmuxNextPalette

extension AgentChatsPalettePage {
    /// The chats page over the app's feed: the palette's choice history of chats ranks it, and a
    /// row opens through the app's Open Chat path: in tab `replacing` when the page was asked for there
    /// (``replacedTab(_:services:)``), else in a new workspace.
    init(services: AppServices, replacing tab: String? = nil) {
        self.init(windows: services.chatsFeed?.windows,
                  history: { [weak services] query in await services?.palette.model.rankerHistory(keyPrefix: "chat:", query: query) },
                  open: { [weak services] key, reveal in services?.chatsOpener.open(key, replacing: tab, reveal: reveal) })
    }

    /// The tab whose place the chat picked takes: the one `/resume` was typed in, a New Tab page, or a
    /// chat with nothing sent yet. nil for any other search (Command-K, Show all), which keeps the chat it left.
    static func replacedTab(_ invocation: ActionInvocation, services: AppServices) -> String? {
        guard let target = invocation.target, target.kind == .tab else { return nil }
        let tabs = services.agentTabs, key = tabs.resolve(target.id)
        let resumes = invocation[AgentPaneModel.resumesHereArgument]?.stringValue == "true"
        return resumes || tabs.isNewTabPage(key) || (tabs.isAgentTab(key) && tabs.session(of: key) == nil) ? key : nil
    }
}
