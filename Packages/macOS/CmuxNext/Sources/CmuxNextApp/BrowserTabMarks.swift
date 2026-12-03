import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextTabs

/// The marks a browser tab's chip draws beside its title, from its live page: its sound (`BrowserTabAudio`) and
/// an agent's automation lease on it (`BrowserAgentLeaseBoard`): the agent's breathing browser glyph while it
/// drives, its still dot while the person holds the tab.
@MainActor
enum BrowserTabMarks {
    static func apply(to item: inout CmuxNextTabs.TabItem, tab: String, state: BrowserTabState?, store: DaemonStore?) {
        item.audio = BrowserTabAudio.badge(state)
        if let lease = BrowserAgentLeaseBoard.shared.lease(for: tab) {
            item.presence = AgentCursorPresenceColors.shared.tabPresence(of: lease, store: store)
        }
    }
}
