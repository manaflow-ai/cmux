@testable import CmuxNextBridge
import Testing

/// A page's peer rows for a session the store holds no record of: the `keepingPeers` rows stay as the store has them,
/// that is absent (a push removed them while the page's later parts were read). #84088's bulk replace made the record
/// from the page's rows alone and brought a kept, removed row back; the per-record code it replaced left it out.
/// Found by AgentWatchBulkReplaceDifferentialTests (fastpath-verify, 2026-12-15).
@MainActor
struct AgentTurnStateReplaceKeptPeerRowTests {
    private let working = AgentPeerRow(name: "peer-a", stale: false, state: .working)
    private let idle = AgentPeerRow(name: "peer-b", stale: false, state: nil)

    @Test func keptPeerRowStaysAbsentOnASessionWithNoRecord() {
        let store = AgentTurnStateStore()
        store.replace(states: AgentTurnStates(), lastMessages: [:], muted: [], titles: [:], details: [:],
                      peers: ["s1": ["peer-a": working, "peer-b": idle]], keepingPeers: ["s1": ["peer-a"]])
        #expect(store.peerRows("s1") == ["peer-b": idle])
    }

    @Test func onlyKeptPeerRowsMakeNoRecord() {
        let store = AgentTurnStateStore()
        store.replace(states: AgentTurnStates(), lastMessages: [:], muted: [], titles: [:], details: [:],
                      peers: ["s1": ["peer-a": working]], keepingPeers: ["s1": ["peer-a"]])
        #expect(store.peerRows("s1").isEmpty)
        #expect(store.recordCount == 0)
    }

    @Test func keptPeerRowTheStoreHoldsStaysAsHeld() {
        let store = AgentTurnStateStore()
        store.apply(session: "s1", state: nil, lastMessage: nil, muted: false, title: nil, detail: nil, peer: idle, peerName: "peer-b")
        let pushed = AgentPeerRow(name: "peer-a", stale: true, state: nil)
        store.apply(session: "s1", state: nil, lastMessage: nil, muted: false, title: nil, detail: nil, peer: pushed, peerName: "peer-a")
        store.replace(states: AgentTurnStates(), lastMessages: [:], muted: [], titles: [:], details: [:],
                      peers: ["s1": ["peer-a": working, "peer-b": idle]], keepingPeers: ["s1": ["peer-a"]])
        #expect(store.peerRows("s1") == ["peer-a": pushed, "peer-b": idle])
    }
}
