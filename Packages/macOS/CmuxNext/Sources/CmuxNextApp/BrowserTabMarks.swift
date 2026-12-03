import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextTabs

/// A browser tab chip's marks: its sound, and an agent's lease (a breathing glyph while it drives, a dot while the person holds it).
@MainActor enum BrowserTabMarks {
    static func apply(to item: inout CmuxNextTabs.TabItem, tab: String, state: BrowserTabState?, leases: BrowserAgentLeaseBoard?, store: DaemonStore?) {
        item.audio = BrowserTabAudio.badge(state)
        if let lease = leases?.lease(for: tab) { item.presence = AgentCursorPresenceColors.shared.tabPresence(of: lease, store: store) }
    }
}
