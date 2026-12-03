import CmuxNextAgentCursor
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextTabs
import QuartzCore

/// Browser cursors in the presence color of the agent driving them (cx-gg84):
/// a lease names its holder's terminal, and that terminal's tab presence
/// gives the color key the sidebar dot, the tab chip and the pane tag use.
/// With the presence toggle off, or a lease that names no terminal, the
/// cursor keeps its session's cmux-cua palette color. A cursor takes its
/// color when it first draws; the lease frame comes before the act's input.
@MainActor
final class AgentCursorPresenceColors {
    static let shared = AgentCursorPresenceColors()

    private struct Holder {
        var session: String
        var terminal: ResourceID
    }

    /// Per leased target, the session holding it and that session's terminal.
    private var holders: [String: Holder] = [:]

    /// One lease frame: a clear (`lease` nil) or a lease without a terminal
    /// forgets the target.
    func leaseChanged(target: String, session: String?, terminal: String?) {
        if let session, let terminal {
            holders[target] = Holder(session: session, terminal: ResourceID(rawValue: terminal))
        } else {
            holders[target] = nil
        }
    }

    /// The fill for `session`'s cursor; `enabled` is the presence toggle.
    func color(for session: String, store: DaemonStore?, enabled: Bool = SidebarTunables.presenceDots.value) -> CGColor {
        guard enabled, let key = presenceKey(for: session, store: store) else {
            return AgentCursorStack.sessionColor(session)
        }
        return AgentPresenceColor(key: key).color.cgColor
    }

    /// The presence color key of `session`'s terminal, when the lease named one that is in `store`.
    private func presenceKey(for session: String, store: DaemonStore?) -> String? {
        guard let terminal = holders.values.first(where: { $0.session == session })?.terminal,
              let tab = store?.tab(terminalResource: terminal) else { return nil }
        return SidebarMapping.shared.presenceColorKey(tab)
    }

    /// The mark a leased browser tab's chip draws: the agent's breathing browser glyph while it drives,
    /// its dot while the person holds the tab, in its terminal's presence color when known.
    func tabPresence(of lease: BrowserAgentLeaseBoard.Lease, store: DaemonStore?) -> TabPresence {
        TabPresence(colorKey: presenceKey(for: lease.session, store: store) ?? lease.session, summary: lease.summary,
                           drive: lease.agentDrives ? .browser : nil)
    }
}
