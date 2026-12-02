import CmuxNextAgentPane
import Foundation

extension AgentTabStore {
    /// The engine thread agent tab `key`'s page shows now (``AgentPaneEngineLink/location``): nil
    /// when the page shows no thread of this Mac (a draft, a settings page, another machine's
    /// chat). Before the page booted, the tab's recorded chat.
    func engineThread(of key: String) -> String? {
        if let location = views[resolvedKey(tabKey(key))]?.engineLink.location { return location.threadId }
        return session(of: key)
    }

    /// The tab of this Mac whose page shows engine thread `thread` now.
    func engineTab(showing thread: String) -> String? {
        guard let key = tab(showing: thread), engineThread(of: key) == thread else { return nil }
        return key
    }
}
