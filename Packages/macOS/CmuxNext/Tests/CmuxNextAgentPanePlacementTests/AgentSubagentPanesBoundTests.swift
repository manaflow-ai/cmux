@testable import CmuxNextAgentPanePlacement
import Testing

@MainActor @Suite(.serialized) struct AgentSubagentPanesBoundTests {
    @Test func dropRemovesClosedSourceImmediatelyAndDeferredBusyTrackerOnFinish() {
        let closed = AgentSubagentPanes.chat("drop-sess-closed", source: "src-closed")
        closed.record("agent-a", tab: "sub-tab-closed")

        let open = AgentSubagentPanes.chat("drop-sess-open", source: "src-open")
        open.record("agent-b", tab: "sub-tab-open")

        let busy = AgentSubagentPanes.chat("drop-sess-busy", source: "src-busy")
        busy.record("agent-c", tab: "sub-tab-busy")
        #expect(busy.begin("agent-next", focus: false, chat: "src-busy"))

        AgentSubagentPanes.drop(source: "src-closed")
        AgentSubagentPanes.drop(source: "src-busy")

        // Closed idle tracker removed immediately; open and in-flight trackers kept.
        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-closed", resolve: { $0 }) == nil)
        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-open", resolve: { $0 }) == "src-open")
        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-busy", resolve: { $0 }) == "src-busy")

        // Once the busy tracker finishes its final open, it removes itself automatically.
        #expect(busy.finish() == nil)
        #expect(AgentSubagentPanes.opener(ofTab: "sub-tab-busy", resolve: { $0 }) == nil)

        // Clean up remaining test tracker.
        AgentSubagentPanes.drop(source: "src-open")
    }
}
