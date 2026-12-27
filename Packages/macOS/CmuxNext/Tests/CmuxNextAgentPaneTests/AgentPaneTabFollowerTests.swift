@testable import CmuxNextAgentPane
import Testing

/// When a page goes to the chat its tab is recorded on (``AgentPaneTabFollower``).
@MainActor struct AgentPaneTabFollowerTests {
    private func record(_ session: String?, tab: String = "t1") -> AgentPaneTabRecord { AgentPaneTabRecord(tab: tab, session: session) }

    @Test func aChangeAnotherDeviceMadeIsFollowed() {
        #expect(AgentPaneTabFollower().followed(record("b"), after: record("a"), shown: "a") == "b")
    }

    /// The page slept while the phone switched, and is built again on the chat it knew.
    @Test func aChangeMadeWhileThePageSleptIsFollowed() {
        #expect(AgentPaneTabFollower().followed(record("b"), after: nil, shown: "a") == "b")
        #expect(AgentPaneTabFollower().followed(record("b"), after: record("x", tab: "t0"), shown: "a") == "b")
    }

    @Test func thePagesOwnSwitchIsNot() {
        #expect(AgentPaneTabFollower().followed(record("b"), after: record("a"), shown: "b") == nil)
    }

    /// The store refused the page's own switch from a to b and shows a again.
    @Test func aRefusedSwitchLeavesThePageWhereThePersonTookIt() {
        let follower = AgentPaneTabFollower()
        follower.refusedBind = "b"
        #expect(follower.followed(record("a"), after: record("b"), shown: "b") == nil)
    }

    @Test func aLateHarnessForTheChatLeftNeverTakesTheTabBack() {
        let follower = AgentPaneTabFollower()
        #expect(!follower.moved(from: "a"))
        follower.record = { AgentPaneTabRecord(tab: "t1", session: "b") }
        #expect(follower.moved(from: "a"))
        follower.record = { AgentPaneTabRecord(tab: "t1", session: nil) }
        #expect(!follower.moved(from: "a"))
    }
}
