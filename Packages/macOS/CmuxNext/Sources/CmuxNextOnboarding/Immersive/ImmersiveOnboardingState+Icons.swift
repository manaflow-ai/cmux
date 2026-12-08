import AppKit

extension ImmersiveOnboardingState {
    /// An agent row's brand icon: the one `loadAgentIcons` kept, else the host's, read when the row is shown.
    /// The Agents list arrives after `refresh` returns (a Task), so a load on entering the stage found no rows
    /// and a first run showed grey squares until the window was focused again. Reads only: the payload's
    /// observation must not write state, and the page provider caches the encoded image per agent.
    func agentIcon(for agent: OnboardingAgent) -> NSImage? {
        agentIcons[agent.id] ?? host?.agentIcon(agent, side: 24)
    }
}
