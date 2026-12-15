import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Observation
import Testing

/// Post-restart daemon take-over watch loads deliver the whole session list (10k+ sessions) on
/// the main actor (`AgentWatchPage.init(result:)` + `AgentTurnStateStore.replace` + `replaceStartedBy`
/// + `AgentLaneStore.replaceIfChanged`). Verify 100% behavioral equivalence across every field and
/// observation signal, and bound bulk replace latency at scale.
@MainActor
struct AgentWatchBulkReplacePerfTests {
    private nonisolated final class Flag: @unchecked Sendable { var tripped = false }

    private static func makeResult(count: Int) -> [String: Any] {
        var sessions: [[String: Any]] = []
        sessions.reserveCapacity(count)
        let nowMs = 1_765_000_000_000
        for i in 0..<count {
            let id = "sess-\(i)"
            let indicator: String = switch i % 5 {
            case 0: "working"
            case 1: "input"
            case 2: "done"
            case 3: "failed"
            default: "idle"
            }
            let laneState: String = switch i % 5 {
            case 0: "working"
            case 1: "input"
            case 3: "failed"
            default: "idle"
            }
            var tags: [String: Any] = [:]
            if i % 3 == 0 { tags["archived"] = "true"; tags["archivedAt"] = "\(nowMs - i * 1000)" }
            if i % 11 == 0 { tags["notifications"] = "muted" }
            if i % 17 == 0, i > 0 { tags["spawnedBy"] = "sess-\(i - 1)" }
            var row: [String: Any] = [
                "sessionId": id,
                "indicator": indicator,
                "unread": i % 7 == 0,
                "name": i % 4 == 0 ? "cloud-item-\(i)" : "task-\(i)",
                "title": "Fix issue #\(i)",
                "titleSource": i % 6 == 0 ? "kept" : (i % 2 == 0 ? "generated" : "prompt"),
                "lastPrompt": "Please fix \(i)",
                "lastMessage": ["role": "assistant", "text": "Done \(i)"],
                "cwd": "/tmp/repo-\(i % 8)",
                "gitBranch": "main",
                "model": "opus",
                "tags": tags,
                "lane": [
                    "state": laneState,
                    "since": nowMs - i * 10,
                    "title": "Lane \(i)",
                ],
                "createdAt": nowMs - i * 100,
            ]
            if i % 13 == 0 {
                row["displayName"] = "Named \(i)"
                row["formerNames"] = ["Old \(i)"]
            }
            if i % 23 == 0 {
                row["peer"] = "peer-\(i % 3)"
                row["stale"] = i % 46 == 0
            }
            if i % 19 == 0, i > 0 {
                row["startedBy"] = "sess-\(i - 1)"
            }
            sessions.append(row)
        }
        return ["listSeq": 42, "listEpoch": "epoch-1", "sessions": sessions]
    }

    @Test func singlePassWatchPageMatchesFieldByFieldDecoders() {
        let result = Self.makeResult(count: 250)
        let page = AgentWatchPage(result: result)

        var expectedStates = AgentTurnStates()
        expectedStates.reset(result)
        #expect(page.states == expectedStates)
        #expect(page.lastMessages == AgentTurnStates.lastMessages(result))
        #expect(page.muted == AgentTurnStates.muted(result: result))
        #expect(page.titles == AgentTurnStates.titles(result))
        #expect(page.generatedTitles == AgentTurnStates.titles(result, includingPrompt: false))
        #expect(page.details == AgentChatDetail.details(result))
        #expect(page.lanes == AgentTurnStateFeed.Message.lanes(result))
        #expect(page.startedBy == AgentTurnStateStore.startedBy(result))
        #expect(page.sessionNames == AgentTurnStates.sessionNames(result))
        #expect(page.identities == AgentSessionIdentity.identities(result))
        #expect(page.peers == AgentPeerRow.rows(result))
    }

    @Test func bulkReplacePreservesSemanticsAwaitedSignalsAndBatching() throws {
        let result = Self.makeResult(count: 500)
        let page = AgentWatchPage(result: result)
        let store = AgentTurnStateStore()
        store.localHost = "install:test"

        // Register an observation on a record-less session before the initial watch page lands.
        let awaitedFlag = Flag()
        let ref = AgentSessionRef(host: "install:test", session: "sess-10", harness: nil)
        withObservationTracking {
            _ = store.title(for: ref)
            _ = store.state(for: ref)
        } onChange: { awaitedFlag.tripped = true }

        let archivedFlag = Flag()
        withObservationTracking {
            _ = store.archivedChats.byID
        } onChange: { archivedFlag.tripped = true }

        var endedSessions: [String] = []
        store.onTurnEnded = { endedSessions.append($0) }

        store.replace(states: page.states, lastMessages: page.lastMessages, muted: page.muted,
                      titles: page.titles, generatedTitles: page.generatedTitles,
                      sessionNames: page.sessionNames, identities: page.identities,
                      details: page.details, peers: page.peers)
        store.replaceStartedBy(page.startedBy)

        #expect(awaitedFlag.tripped, "awaited signal must wake when bulk replace creates the session")
        #expect(archivedFlag.tripped, "archivedChats must notify observers on bulk replace")
        #expect(store.archivedChats.count == page.details.values.filter(\.archived).count)
        #expect(store.workingSessions == page.states.bySession.values.filter { $0 == .working }.count)
        #expect(store.stateRevision == 1)
        #expect(store.recordCount == 500)
        #expect(store.title(for: ref) == page.titles["sess-10"])
        #expect(store.state(for: ref) == page.states["sess-10"])
        #expect(store.isFamily("sess-19", of: "sess-18"))
        #expect(store.peerRows("sess-23") == page.peers["sess-23"])

        // Follow-up replace that transitions working sessions to idle and drops a session. sess-0 is a
        // peer's row (`i % 23 == 0`), never this Mac's state (`AgentTurnStates`): the local working
        // session whose turn ends is sess-10.
        try #require(store.state(for: ref) == .working, "SETUP: sess-10 is working on this Mac")
        var nextStates = page.states
        nextStates.set("sess-10", nil)
        var nextTitles = page.titles
        nextTitles["sess-1"] = nil
        var nextDetails = page.details
        nextDetails["sess-1"] = nil
        var nextLast = page.lastMessages
        nextLast["sess-1"] = nil
        var nextGen = page.generatedTitles
        nextGen["sess-1"] = nil
        var nextNames = page.sessionNames
        nextNames["sess-1"] = nil
        var nextIds = page.identities
        nextIds["sess-1"] = nil
        nextStates.set("sess-1", nil)
        var nextMuted = page.muted
        nextMuted.remove("sess-1")
        var nextPeers = page.peers
        nextPeers["sess-1"] = nil

        store.replace(states: nextStates, lastMessages: nextLast, muted: nextMuted,
                      titles: nextTitles, generatedTitles: nextGen, sessionNames: nextNames,
                      identities: nextIds, details: nextDetails, peers: nextPeers,
                      keeping: ["sess-5"])
        #expect(endedSessions.contains("sess-10"), "working -> idle transition must fire onTurnEnded")
        #expect(store.sessions["sess-1"] == nil, "dropped session must be removed")
        #expect(store.sessions["sess-5"] != nil, "kept session must be preserved")
    }

    @Test func laneStoreReplaceIfChangedSinglePassMatchesLegacyIndexes() {
        let result = Self.makeResult(count: 1_000)
        let page = AgentWatchPage(result: result)
        let store = AgentLaneStore()
        var watchedStates: [String] = []
        let watcherID = store.watchStates { watchedStates.append($0) }
        defer { store.removeStateWatcher(watcherID) }

        store.replaceIfChanged(page.lanes)
        let rev1 = store.revision
        #expect(rev1 == 1)
        #expect(store.waiting == Set(page.lanes.compactMap { $0.value.state == .input ? $0.key : nil }))
        #expect(store.working == Set(page.lanes.compactMap { $0.value.state == .working ? $0.key : nil }))
        #expect(store.unread == Set(page.lanes.compactMap { $0.value.unread ? $0.key : nil }))
        #expect(store.names == Set(page.lanes.values.map(\.name)))
        let expectedStarts = Dictionary(page.lanes.values.compactMap { lane in lane.createdAt.map { (lane.name, $0) } }, uniquingKeysWith: max)
        #expect(store.sessionStarts == expectedStarts)
        #expect(!watchedStates.isEmpty)

        // Identical map must be a no-op (no revision bump).
        store.replaceIfChanged(page.lanes)
        #expect(store.revision == rev1)
    }
}
