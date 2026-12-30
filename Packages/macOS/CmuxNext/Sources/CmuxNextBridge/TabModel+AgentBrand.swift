import CmuxNextDaemon
import CmuxNextTabs

extension TabModel {
    /// The brand id (design/agent-icons) of what runs in the tab: an agent chat's harness,
    /// else the agent a hook reported in a live terminal until its session ends (cx-ag5.3).
    var agentBrand: String? {
        if let harness = agentSession?.harness { return TabAgentBrandLookup.brandID(for: harness) }
        guard !dead, let agent, agent.state != .done else { return nil }
        return TabAgentBrandLookup.brandID(for: agent.agent)
    }

    /// The name of that agent ("Claude Code", "Codex"), or nil when cmux does not list it.
    var agentName: String? {
        let id = agentSession?.harness ?? (dead || agent?.state == .done ? nil : agent?.agent)
        return id.flatMap { TabAgentBrandLookup.displayName(for: $0) }
    }
}
