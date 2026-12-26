@testable import CmuxNextAgentPane
import Testing

/// When a page goes to the chat its tab is recorded on (``AgentPaneModel/followed(_:after:)``).
@MainActor struct AgentPaneTabFollowTests {
    private func model(_ session: String) -> AgentPaneModel {
        let model = AgentPaneModel(host: PreviewAgentPaneHost(), attentionTabs: AttentionTabs())
        model.adoptSession(session)
        return model
    }

    private func record(_ session: String?, tab: String = "t1") -> AgentPaneTabRecord { AgentPaneTabRecord(tab: tab, session: session) }

    @Test func aChangeAnotherDeviceMadeIsFollowed() {
        #expect(model("a").followed(record("b"), after: record("a")) == "b")
    }

    /// The page slept while the phone switched, and is built again on the chat it knew.
    @Test func aChangeMadeWhileThePageSleptIsFollowed() {
        #expect(model("a").followed(record("b"), after: nil) == "b")
        #expect(model("a").followed(record("b"), after: record("x", tab: "t0")) == "b")
    }

    @Test func thePagesOwnSwitchIsNot() {
        #expect(model("b").followed(record("b"), after: record("a")) == nil)
    }

    /// The store refused the page's own switch from a to b and shows a again.
    @Test func aRefusedSwitchLeavesThePageWhereThePersonTookIt() {
        let page = model("b")
        page.refusedBind = "b"
        #expect(page.followed(record("a"), after: record("b")) == nil)
    }

    @Test func aLateHarnessForTheChatLeftNeverTakesTheTabBack() {
        let page = model("a")
        #expect(!page.tabMoved(from: "a"))
        page.tabRecord = { AgentPaneTabRecord(tab: "t1", session: "b") }
        #expect(page.tabMoved(from: "a"))
        page.tabRecord = { AgentPaneTabRecord(tab: "t1", session: nil) }
        #expect(!page.tabMoved(from: "a"))
    }
}
