import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// A build without the Feed (`FeedGate`, Release) reads none of what only the Feed shows: no
/// finished-turn cards, no history of them on connect, no whole-reply transcript reads. The asks
/// stay: Workspaces' Needs-you marks (`waitingFor`) and a notification's answer read them.
@MainActor
@Suite struct FeedCardsGateTests {
    func session() throws -> AcpmuxSession {
        let line = #"{"sessionId":"s1","name":"fix","harness":"claude","cwd":"/tmp/w","status":"ready","pendingPermissions":1,"lastSeq":3,"preview":"Done.","lastTurn":{"status":"completed","turnId":"t1"}}"#
        return try #require(AcpmuxSession(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))))
    }

    let request: JSONValue = try! JSONDecoder().decode(JSONValue.self, from: Data(#"{"toolCall":{"toolCallId":"c","title":"rm","kind":"execute"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}"#.utf8))

    func feed(cards: Bool) -> (LiveFeed, FeedStore) {
        let store = FeedStore(items: [])
        let feed = LiveFeed(store: store, hub: AcpmuxHub(), place: { _ in nil })
        feed.cards = cards
        return (feed, store)
    }

    @Test func theGateFollowsTheBuild() {
        // A DEBUG test build is a DEV build: cards on by default, as before.
        #expect(LiveFeed(store: FeedStore(items: []), hub: nil, place: { _ in nil }).cards == FeedGate.feedEnabled)
    }

    @Test func releaseMakesNoTurnCardsAndReadsNoHistory() throws {
        let (feed, store) = feed(cards: false)
        let session = try session()
        feed.handle(.sessionsLoaded([session]), sessions: ["s1": session])
        feed.handle(.sessionChanged(session, recordKind: "turn_result", seq: 3), sessions: ["s1": session])
        #expect(store.items.isEmpty)
        #expect(feed.replyReads.isEmpty)
        // An ask is still tracked: the workspace row says the agent is waiting.
        feed.handle(.permissionPending(sessionID: "s1", permissionID: "perm", request: request), sessions: ["s1": session])
        #expect(feed.waitingFor == ["s1": .permission])
    }

    @Test func devStillMakesTurnCards() throws {
        let (feed, store) = feed(cards: true)
        let session = try session()
        feed.handle(.sessionsLoaded([session]), sessions: ["s1": session])
        #expect(store.items.count == 1)
        feed.handle(.permissionPending(sessionID: "s1", permissionID: "perm", request: request), sessions: ["s1": session])
        #expect(store.items.contains { $0.id == "ask-perm" })
    }
}
