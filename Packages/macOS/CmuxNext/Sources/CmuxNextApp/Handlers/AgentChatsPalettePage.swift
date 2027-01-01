import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextPalette

extension AgentChatsPalettePage {
    /// The chats page over the app's feed: the palette's choice history of chats ranks it, and a
    /// row opens through the app's Open Chat path, in the tab `invocation` gives up (``replacedTab(_:key:isEmpty:)``) if any.
    init(services: AppServices, for invocation: ActionInvocation = ActionInvocation()) {
        let tabs = services.agentTabs
        let tab = Self.replacedTab(invocation, key: tabs.resolve, isEmpty: { tabs.isNewTabPage($0) || (tabs.isAgentTab($0) && tabs.session(of: $0) == nil) })
        self.init(windows: services.chatsFeed?.windows,
                  history: { [weak services] query in await services?.palette.model.rankerHistory(keyPrefix: "chat:", query: query) },
                  open: { [weak services] key, reveal in services?.chatsOpener.open(key, replacing: tab, reveal: reveal) })
    }
}
