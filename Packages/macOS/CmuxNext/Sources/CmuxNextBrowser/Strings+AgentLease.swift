import Foundation

// An agent's tab: its badge, the Take over card and the Hand back pill (BrowserAgentLeaseCard).
extension Strings {
    /// The Take over card's line while an agent drives the tab (`%@` is the agent's name).
    static func agentLeaseUsing(_ agent: String) -> String {
        String(format: String(localized: "browser.agentLease.using", defaultValue: "%@ is using this tab", bundle: .localizedModule), agent)
    }
    /// The card's one button: the person takes the tab from the agent.
    static var agentLeaseTakeOver: String {
        String(localized: "browser.agentLease.takeOver", defaultValue: "Take Over", bundle: .localizedModule)
    }
    /// The pill's button after the person took the tab (`%@` is the agent's name).
    static func agentLeaseHandBack(_ agent: String) -> String {
        String(format: String(localized: "browser.agentLease.handBackTo", defaultValue: "Hand Back to %@", bundle: .localizedModule), agent)
    }
    /// The pill's line while the agent asks for the tab back (`%@` is the agent's name).
    static func agentLeaseWaiting(_ agent: String) -> String {
        String(format: String(localized: "browser.agentLease.waiting", defaultValue: "%@ is waiting for this tab", bundle: .localizedModule), agent)
    }
    /// The pill's button while the agent waits.
    static var agentLeaseHandBackShort: String {
        String(localized: "browser.agentLease.handBack", defaultValue: "Hand Back", bundle: .localizedModule)
    }
    /// VoiceOver's summary of a tab the person took from its agent (`%@` is the agent's name).
    static func agentLeaseTookOver(_ agent: String) -> String {
        String(format: String(localized: "browser.agentLease.tookOver", defaultValue: "You took this tab from %@", bundle: .localizedModule), agent)
    }
}
