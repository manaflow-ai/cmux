import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextBridge
import Foundation
import Testing

/// Live local session census derived from ``AgentTurnStateFeed``'s connected `_acpmux/watch`
/// push stream: tracks drafts, turns, background work, and Home Chief turns without polling
/// `_acpmux/sessions`.
@MainActor
struct AgentWatchCensusTests {
    private func message(_ object: [String: Any]) throws -> AgentTurnStateFeed.Message {
        try #require(AgentTurnStateFeed.Message(line: try JSONSerialization.data(withJSONObject: object)))
    }

    private func makeFeed(mirroring: String? = nil) -> AgentTurnStateFeed {
        AgentTurnStateFeed(socketPath: "/tmp/test-acpmux.sock", turns: AgentTurnStateStore(),
                           lanes: AgentLaneStore(), mirroring: mirroring)
    }

    @Test func summarizesLocalNonClosedRowsAndIgnoresPeersAndClosed() throws {
        let feed = makeFeed()
        #expect(feed.liveCensus == nil, "nil before initial page completes")

        feed.handle(try message(["jsonrpc": "2.0", "id": 1, "result": [
            "_meta": ["acpmux": ["capabilities": [AgentListFollow.capability, AgentWatchSessionFacts.idleFactsCapability]]],
        ]]))
        feed.handle(try message(["jsonrpc": "2.0", "id": 2, "result": [
            "listSeq": 10, "listEpoch": "run-1",
            "sessions": [
                ["sessionId": "quiet", "status": "idle"],
                ["sessionId": "draft", "status": "idle", "hasDraft": true],
                ["sessionId": "below", "status": "idle", "workingBelow": true],
                ["sessionId": "ready", "status": "ready"],
                ["sessionId": "turn-late", "status": "running", "title": "Late", "turn": ["startedAt": 20]],
                ["sessionId": "turn-early", "status": "waiting", "name": "Early", "turn": ["startedAt": 10]],
                ["sessionId": "chief", "status": "running", "tags": ["cmux.chief": "home-1"]],
                ["sessionId": "closed-draft", "status": "closed", "hasDraft": true],
                ["sessionId": "peer-draft", "peer": "box", "status": "running", "hasDraft": true],
            ],
        ]]))

        let census = try #require(feed.liveCensus)
        #expect(census.idleFactsKnown)
        #expect(census.live == 3)
        #expect(census.inTurn == 2)
        #expect(census.inTurnNames == ["Early", "Late"])
        #expect(census.chiefInTurn)
        #expect(census.drafts == 1)
        #expect(census.workingBelow == 1)
    }

    @Test func sessionChangedPushesUpdateDraftsPurgesAndCloseWithoutPolling() throws {
        let feed = makeFeed()
        feed.handle(try message(["jsonrpc": "2.0", "id": 1, "result": [
            "_meta": ["acpmux": ["capabilities": [AgentListFollow.capability, AgentWatchSessionFacts.idleFactsCapability]]],
        ]]))
        feed.handle(try message(["jsonrpc": "2.0", "id": 2, "result": [
            "listSeq": 1, "listEpoch": "e1",
            "sessions": [
                ["sessionId": "s1", "status": "idle", "hasDraft": true],
                ["sessionId": "s2", "status": "idle"],
            ],
        ]]))
        #expect(feed.liveCensus?.drafts == 1)

        // Peer push for the same id must not overwrite local census facts.
        feed.handle(try message(["jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": [
            "sessionId": "s1", "peer": "box", "kind": "status", "listSeq": 2,
            "session": ["sessionId": "s1", "peer": "box", "status": "idle", "hasDraft": false],
        ]]))
        #expect(feed.liveCensus?.drafts == 1)

        // Adding a draft on s2 increments drafts.
        feed.handle(try message(["jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": [
            "sessionId": "s2", "kind": "row", "listSeq": 3,
            "session": ["sessionId": "s2", "status": "idle", "hasDraft": true],
        ]]))
        #expect(feed.liveCensus?.drafts == 2)

        // Clearing s1's draft drops it from the census.
        feed.handle(try message(["jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": [
            "sessionId": "s1", "kind": "row", "listSeq": 4,
            "session": ["sessionId": "s1", "status": "idle", "hasDraft": false],
        ]]))
        #expect(feed.liveCensus?.drafts == 1)

        // Purging s2 brings drafts to 0.
        feed.handle(try message(["jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": [
            "sessionId": "s2", "kind": "purged", "listSeq": 5,
        ]]))
        #expect(feed.liveCensus?.drafts == 0)
    }

    @Test func cursorFollowUpdatesAndRemovesLocalCensusRows() throws {
        let feed = makeFeed()
        feed.handle(try message(["jsonrpc": "2.0", "id": 1, "result": [
            "_meta": ["acpmux": ["capabilities": [AgentListFollow.capability, AgentWatchSessionFacts.idleFactsCapability]]],
        ]]))
        feed.handle(try message(["jsonrpc": "2.0", "id": 2, "result": [
            "listSeq": 1, "listEpoch": "e1",
            "sessions": [["sessionId": "a", "status": "idle", "hasDraft": true]],
        ]]))
        #expect(feed.liveCensus?.drafts == 1)

        feed.handle(try message(["jsonrpc": "2.0", "id": 2, "result": [
            "follow": true, "listSeq": 5, "listEpoch": "e1", "more": false,
            "sessions": [["sessionId": "b", "status": "running", "name": "optchat-chief"]],
            "gone": [["sessionId": "a"]],
        ]]))
        let census = try #require(feed.liveCensus)
        #expect(census.drafts == 0)
        #expect(census.chiefInTurn)
    }

    @Test func olderDaemonWithoutIdleFactsCapabilityMarksIdleFactsUnknown() throws {
        let feed = makeFeed()
        feed.handle(try message(["jsonrpc": "2.0", "id": 1, "result": [
            "_meta": ["acpmux": ["capabilities": ["acpmux-v1"]]],
        ]]))
        feed.handle(try message(["jsonrpc": "2.0", "id": 2, "result": [
            "sessions": [["sessionId": "a", "status": "idle"]],
        ]]))
        let census = try #require(feed.liveCensus)
        #expect(!census.idleFactsKnown)
    }

    @Test func mirrorFeedNeverSuppliesLocalCensus() throws {
        let mirror = makeFeed(mirroring: "chief:1")
        mirror.handle(try message(["jsonrpc": "2.0", "id": 1, "result": [
            "_meta": ["acpmux": ["capabilities": [AgentWatchSessionFacts.idleFactsCapability]]],
        ]]))
        mirror.handle(try message(["jsonrpc": "2.0", "id": 2, "result": [
            "sessions": [["sessionId": "a", "status": "idle", "hasDraft": true]],
        ]]))
        #expect(mirror.liveCensus == nil)
    }
}
