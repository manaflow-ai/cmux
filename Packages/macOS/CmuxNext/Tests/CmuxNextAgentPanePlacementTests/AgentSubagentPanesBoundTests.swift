@testable import CmuxNextAgentPanePlacement
import Testing

@MainActor @Suite(.serialized) struct AgentSubagentPanesBoundTests {
    @Test func idleSessionsEvictOldestPastCapWhileKeepingActive() {
        let total = AgentSubagentPanes.maxSessions + 16
        for i in 0..<total {
            let panes = AgentSubagentPanes.chat("bound-sess-\(i)", source: "src-\(i)")
            panes.record("agent-\(i)", tab: "sub-tab-\(i)")
        }
        // Earliest idle session was evicted once maxSessions was exceeded.
        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-0", resolve: { $0 }) == nil)
        // Most recent session remains tracked.
        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-\(total - 1)", resolve: { $0 }) == "src-\(total - 1)")
    }
}
