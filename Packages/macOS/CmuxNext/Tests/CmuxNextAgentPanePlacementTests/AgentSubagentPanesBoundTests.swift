@testable import CmuxNextAgentPanePlacement
import Testing

@MainActor @Suite(.serialized) struct AgentSubagentPanesBoundTests {
    @Test func dropRemovesClosedSourceTrackerWithoutAffectingOpenChatsOrInFlightOpens() {
        let closed = AgentSubagentPanes.chat("drop-sess-closed", source: "src-closed")
        closed.record("agent-a", tab: "sub-tab-closed")

        let open = AgentSubagentPanes.chat("drop-sess-open", source: "src-open")
        open.record("agent-b", tab: "sub-tab-open")

        let busy = AgentSubagentPanes.chat("drop-sess-busy", source: "src-busy")
        busy.record("agent-c", tab: "sub-tab-busy")
        #expect(busy.begin("agent-next", focus: false, chat: "src-busy"))

        AgentSubagentPanes.drop(source: "src-closed")
        AgentSubagentPanes.drop(source: "src-busy")

        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-closed", resolve: { $0 }) == nil)
        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-open", resolve: { $0 }) == "src-open")
        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-busy", resolve: { $0 }) == "src-busy")

        // Clean up remaining test trackers.
        _ = busy.finish()
        AgentSubagentPanes.drop(source: "src-busy")
        AgentSubagentPanes.drop(source: "src-open")
    }
}
