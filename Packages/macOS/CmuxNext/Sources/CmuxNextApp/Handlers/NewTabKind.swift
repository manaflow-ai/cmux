import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextSettings
import CmuxNextWindowRules

/// What Cmd-T opens in a pane: the rule is Rust's (cmux-window-rules `tabs::new_tab_kind`).
typealias NewTabKind = WindowRules.NewTabKind

extension WindowRules.NewTabKind {
    /// The action that opens this kind on its own, whose title New <Kind> Tab takes in a tab's menu.
    var newActionID: ActionID {
        switch self {
        case .terminal: "newSurface"
        case .browser: "openBrowser"
        case .agent: "palette.newAgentChat"
        case .page: "newTab.page"
        }
    }

    /// The facts of the tab a new tab opens next to: `agent` counts only where the caller counts it.
    static func facts(_ tab: TabModel?, id: String?, agent: Bool, newTabPage: Bool, user: Bool = false, followsSetting: Bool = false,
                      canHostAgent: Bool = false, terminalFirst: Bool = false) -> WindowRules.NewTabFacts {
        let kind: String? = switch tab?.kind {
        case .pty?: "pty"
        case .browser?: "browser"
        case nil: nil
        default: "other"
        }
        return WindowRules.NewTabFacts(selectedKind: kind, engine: tab?.browserEngine, localBrowser: id?.hasPrefix(LocalBrowserTab.prefix) == true,
                                       agent: agent, newTabPage: newTabPage, user: user, followsSetting: followsSetting, canHostAgent: canHostAgent,
                                       terminalFirst: terminalFirst)
    }

    /// The kind New <Kind> Tab opens next to tab `id`, as the user sees it:
    /// agent tabs and New Tab pages count (`newTabOfPaneKind`). A terminal when the FFI does not answer.
    /// A chat tab the app keeps no agent record for (a Mac tab that shows a Cloud chat in place, its own
    /// session and agent unnamed) is still a chat: its daemon record says so (`agentSession`).
    @MainActor static func of(_ id: String, tab: TabModel?, services: AppServices, machine: String? = nil) -> NewTabKind {
        let recorded = services.agentTabs.isAgentTab(id, machine: machine)
        let agent = recorded || tab?.agentSession != nil
        let facts = facts(tab, id: id, agent: agent, newTabPage: recorded && services.agentTabs.isNewTabPage(id, machine: machine))
        return WindowRules().newTabKind(facts)?.sameKind ?? .terminal
    }
}
