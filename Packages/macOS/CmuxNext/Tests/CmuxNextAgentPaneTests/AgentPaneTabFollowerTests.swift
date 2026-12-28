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
        follower.refused("b", kept: "a")
        #expect(follower.followed(record("a"), after: record("b"), shown: "b") == nil)
        #expect(follower.followed(record("c"), after: record("a"), shown: "b") == "c", "the phone moved the tab on since")
    }

    /// That switch failed once and was saved later: the phone's next change is followed again.
    @Test func aBindTakenAfterARefusalFollowsAgain() {
        let follower = AgentPaneTabFollower()
        follower.refused("b", kept: "a")
        follower.bound()
        #expect(follower.followed(record("c"), after: record("b"), shown: "b") == "c")
    }

    /// The harness reply saves a switch that failed to save, but only while the tab is where it was.
    @Test func aFailedSwitchIsSavedByTheNextReply() {
        let follower = AgentPaneTabFollower()
        follower.record = { AgentPaneTabRecord(tab: "t1", session: "a") }
        follower.refused("b", kept: "a")
        #expect(!follower.moved(from: "b"))
        follower.record = { AgentPaneTabRecord(tab: "t1", session: "c") }
        #expect(follower.moved(from: "b"), "another device moved the tab since")
    }

    private actor MovingHost: AgentPaneHostProviding {
        let moved: @MainActor @Sendable () -> Void
        init(_ moved: @escaping @MainActor @Sendable () -> Void) { self.moved = moved }
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
            await moved()
            return AgentPaneHandshake(transport: .acpmuxBridge, sessionId: sessionId)
        }
    }

    private final class Box { weak var model: AgentPaneModel? }

    /// The phone switches the chat while the page is still loading: the page opens the new one.
    @Test func aChangeDuringTheHandshakeIsInItsReply() async throws {
        let box = Box()
        let model = AgentPaneModel(host: MovingHost { box.model?.adoptSession("b") })
        box.model = model
        model.adoptSession("a")
        let reply = await AgentPaneHandshakeReply.reply(to: .ready, in: model)
        let value = try #require(reply["value"] as? [String: Any])
        #expect(value["sessionId"] as? String == "b")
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
