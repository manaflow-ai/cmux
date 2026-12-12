import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextBridge
import Foundation
import Testing

/// A follow on an open watch lays only the rows it changed over the store (`only:`), and leaves
/// it as laying the whole list would. Re-laying the whole list cost a pass over every session on
/// the main thread per follow: 80 to 190 ms each at 11k sessions.
@MainActor
struct TurnStateFollowChangedRowsTests {
    private func row(_ id: String, _ indicator: String, _ text: String, peer: String? = nil, parent: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["sessionId": id, "indicator": indicator, "title": id.uppercased(),
                                  "lastMessage": ["role": "assistant", "text": text]]
        if let peer { row["peer"] = peer }
        if let parent { row["startedBy"] = parent }
        return row
    }

    private func lay(_ page: AgentWatchPage, on turns: AgentTurnStateStore, only: Set<String>? = nil) {
        turns.replace(states: page.states, lastMessages: page.lastMessages, muted: page.muted, titles: page.titles,
                      generatedTitles: page.generatedTitles, sessionNames: page.sessionNames, identities: page.identities,
                      details: page.details, peers: page.peers, only: only)
        turns.replaceStartedBy(page.startedBy, only: only)
    }

    @Test func aFollowsChangedRowsLeaveTheStoreAsTheWholeListWould() throws {
        let first = AgentWatchPage(result: ["listSeq": 1, "listEpoch": "e", "sessions": [
            row("a", "working", "a1"), row("b", "input", "b1"), row("c", "working", "c1", parent: "a"),
            row("p", "working", "p1", peer: "box"),
        ]])
        var whole = first
        let reply = try #require(AgentWatchFollow(result: ["follow": true, "listSeq": 5, "listEpoch": "e", "more": false,
                                                            "sessions": [row("a", "input", "a2"), row("d", "working", "d1", parent: "a")],
                                                            "gone": [["sessionId": "b"], ["sessionId": "p", "peer": "box"]]]))
        whole.lay(reply)
        let changed = Set(reply.rows.map(\.session)).union(reply.gone.map(\.session))
        #expect(changed == ["a", "d", "b", "p"])

        let full = AgentTurnStateStore()
        lay(first, on: full)
        lay(whole, on: full)
        let follow = AgentTurnStateStore()
        lay(first, on: follow)
        lay(whole, on: follow, only: changed)

        for id in ["a", "b", "c", "d", "p", "x"] {
            #expect(follow.sessions[id]?.state == full.sessions[id]?.state, "state of \(id)")
            #expect(follow.lastMessage(session: id) == full.lastMessage(session: id), "last message of \(id)")
            #expect(follow.sessions[id]?.title == full.sessions[id]?.title, "title of \(id)")
            #expect(follow.sessions[id]?.startedBy == full.sessions[id]?.startedBy, "parent of \(id)")
            #expect(follow.peerRows(id) == full.peerRows(id), "peer rows of \(id)")
        }
        #expect(follow.lastMessage(session: "a") == "a2")
        #expect(follow.lastMessage(session: "c") == "c1", "a row the follow does not name stands")
        #expect(follow.lastMessage(session: "b") == nil, "a gone row goes")
        #expect(follow.isFamily("d", of: "a") == full.isFamily("d", of: "a"))
    }
}
