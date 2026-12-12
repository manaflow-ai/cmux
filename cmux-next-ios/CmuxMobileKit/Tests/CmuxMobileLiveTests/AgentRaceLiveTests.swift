import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

@MainActor
@Suite(.timeLimit(.minutes(1))) struct AgentRaceLiveTests {
    @Test func theChatSubscribesToRaceRecordsWithAndWithoutElevation() throws {
        for kinds in [AcpmuxSessionSource.chatKinds, AcpmuxSessionSource.chatKindsWithElevation] {
            let values = try #require(kinds.arrayValue)
            #expect(values.compactMap(\.stringValue).contains("race"))
        }
    }

    @Test func liveRaceUpdatesStayWithTheirParentAndPreserveTheWireSchema() async throws {
        let hub = AcpmuxHub()
        let link = Self.mac()
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        try #require(hub.isReady)
        var parent = hub.raceEvents(parent: "parent-a").makeAsyncIterator()
        var peer = hub.raceEvents(parent: "parent-b").makeAsyncIterator()
        defer { withExtendedLifetime(hub) {} }

        // Wrong scope, direction, kind and schema precede the valid updates. Reading
        // each parent's first update proves those records did not leak into its stream.
        _ = try await hub.request("_test/notify", .object(["events": .array([
            Self.record(Self.race(id: "wrong-parent", parent: "parent-b"), session: "parent-a"),
            Self.record(Self.race(id: "wrong-direction"), session: "parent-a", direction: "in"),
            Self.record(Self.race(id: "wrong-kind"), session: "parent-a", kind: "bookmarks"),
            Self.record(.object(["id": .string("malformed"), "parent": .string("parent-a")]), session: "parent-a"),
            Self.record(Self.race(id: "peer-race", parent: "parent-b"), session: "parent-b"),
            Self.record(Self.race(), session: "parent-a"),
        ])]))

        let parentEvent = try #require(await parent.next())
        guard case .changed(let race) = parentEvent else {
            Issue.record("a live race update was replaced by a refresh")
            return
        }
        #expect(race.id == "race-a")
        #expect(race.parent == "parent-a")
        #expect(race.prompt == "verify the task")
        #expect(race.state == "completed")
        #expect(race.reviewerSessionId == "reviewer-session")
        #expect(race.winnerId == "winner")
        #expect(race.reason == "verified result")
        #expect(race.createdAt == 100)
        #expect(race.updatedAt == 200)
        let winner = try #require(race.winner)
        #expect(winner.target == AgentRaceTarget(harness: "codex", model: "model-a", effort: "high"))
        #expect(winner.sessionId == "winner-session")
        #expect(winner.cwd == "/repo")
        #expect(winner.state == "completed")
        #expect(winner.reply == "verified reply")
        let failed = try #require(race.candidates.last)
        #expect(failed.id == "failed")
        #expect(failed.sessionId == nil)
        #expect(failed.error == "provider refused")

        let peerEvent = try #require(await peer.next())
        guard case .changed(let peerRace) = peerEvent else {
            Issue.record("a peer's live update was replaced by a refresh")
            return
        }
        #expect(peerRace.id == "peer-race")
        #expect(peerRace.parent == "parent-b")
        await hub.bind(nil)
    }

    @Test func theSessionSourceSendsParentScopedListStartAndCancelRPCs() async throws {
        let requests = Requests()
        let hub = AcpmuxHub()
        // The tab id differs from the acpmux session id: the wire calls belong to
        // the session, including when a phone's saved tab has another identity.
        let summary = AgentSessionSummary(id: "saved-tab", name: "Parent", harness: "codex", agentName: "Codex",
                                         cwd: "/repo", workspaceTitle: "w", macName: "Mac")
        let source = hub.source(sessionID: "parent-a", summary: summary)
        let link = Self.mac(requests)
        defer { withExtendedLifetime((hub, source)) {} }
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        try #require(hub.isReady)

        let candidates = [AgentRaceTarget(harness: "codex", model: "model-a", effort: "high"),
                          AgentRaceTarget(harness: "claude", model: "model-b")]
        let reviewer = AgentRaceTarget(harness: "codex", model: "review-model", effort: "medium")
        let listed = try await source.races()
        let started = try await source.startRace(prompt: "verify the task", candidates: candidates, reviewer: reviewer)
        let cancelled = try await source.cancelRace(started.id)

        #expect(listed.count == 1)
        #expect(listed.first?.id == "race-a")
        #expect(listed.first?.parent == "parent-a")
        #expect(listed.first?.state == "completed")
        #expect(started.id == "race-a")
        #expect(started.parent == "parent-a")
        #expect(started.state == "running")
        #expect(started.candidates.map(\.target) == candidates)
        #expect(cancelled.id == started.id)
        #expect(cancelled.parent == "parent-a")
        #expect(cancelled.state == "cancelled")
        #expect(cancelled.winner?.reply == "verified reply")

        let calls = requests.all.filter { $0["method"]?.stringValue?.hasPrefix("_acpmux/race/") == true }
        #expect(calls.compactMap { $0["method"]?.stringValue } == [
            "_acpmux/race/list", "_acpmux/race/start", "_acpmux/race/cancel",
        ])
        try #require(calls.count == 3)
        #expect(calls[0]["params"] == .object(["parent": .string("parent-a")]))
        #expect(calls[1]["params"] == .object([
            "parent": .string("parent-a"), "prompt": .string("verify the task"),
            "candidates": .array([
                .object(["harness": .string("codex"), "model": .string("model-a"), "effort": .string("high")]),
                .object(["harness": .string("claude"), "model": .string("model-b")]),
            ]),
            "reviewer": .object(["harness": .string("codex"), "model": .string("review-model"), "effort": .string("medium")]),
        ]))
        #expect(calls[2]["params"] == .object(["parent": .string("parent-a"), "raceId": .string("race-a")]))
        await hub.bind(nil)
    }

    @Test func reconnectRefreshesAllRacesThenRefreshesOnlyTheAttachedParent() async throws {
        let hub = AcpmuxHub()
        let summary = AgentSessionSummary(id: "parent-a", name: "Parent", harness: "codex", agentName: "Codex",
                                         cwd: "/repo", workspaceTitle: "w", macName: "Mac")
        let source = hub.source(sessionID: "parent-a", summary: summary)
        var parent = source.raceEvents().makeAsyncIterator()
        var peer = hub.raceEvents(parent: "parent-b").makeAsyncIterator()
        defer { withExtendedLifetime((hub, source)) {} }

        for connection in 0..<2 {
            let link = Self.mac()
            await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
            try #require(hub.isReady)
            #expect(Self.isRefresh(await parent.next()), "binding refreshes this parent's race list")
            #expect(Self.isRefresh(await peer.next()), "binding refreshes every other parent's race list")
            #expect(Self.isRefresh(await parent.next()), "a successful attach closes the list-to-subscription gap")
            #expect(!source.loadsHistory, "the second refresh follows a successful catch-up")

            // The attach's refresh must not reach another chat. A known peer event
            // follows it, so an accidental broadcast fails without a timer or sleep.
            let marker = "peer-\(connection)"
            _ = try await hub.request("_test/notify", .object(["events": .array([
                Self.record(Self.race(id: marker, parent: "parent-b"), session: "parent-b"),
            ])]))
            let event = try #require(await peer.next())
            guard case .changed(let race) = event else {
                Issue.record("attaching one parent refreshed an unrelated parent's races")
                return
            }
            #expect(race.id == marker)
            await hub.bind(nil)
        }
    }

    @Test func listRecoversOnceWhenItsChannelCloses() async throws {
        let hub = AcpmuxHub()
        let source = Self.parentSource(hub)
        let calls = Requests()
        let (sent, notice) = AsyncStream<Void>.makeStream()
        let first = try await Self.mac(calls, drop: ["_acpmux/race/list"]) { _ in notice.yield(()) }
            .openChannel(service: "acpmux", args: [:])
        let replacement = try await Self.mac(calls).openChannel(service: "acpmux", args: [:])
        await hub.bind(first)
        try #require(hub.isReady)
        hub.onStall = { [weak hub] in await hub?.bind(replacement) }

        let list = Task { try await source.races() }
        defer { list.cancel() }
        var requests = sent.makeAsyncIterator()
        _ = await requests.next()
        await first.close(code: "eof", reason: "test channel closed")

        let races = try await list.value
        #expect(races.map(\.id) == ["race-a"])
        #expect(calls.raceMethods == ["_acpmux/race/list", "_acpmux/race/list"])
        await hub.bind(nil)
    }

    @Test func startTimesOutWithoutSendingAgainOrRecoveringTheChannel() async throws {
        let hub = AcpmuxHub()
        let clock = LinkTestClock()
        defer { clock.stop() }
        hub.steadyClock = clock
        let source = Self.parentSource(hub)
        let calls = Requests()
        let (sent, notice) = AsyncStream<Void>.makeStream()
        let mac = Self.mac(calls, drop: ["_acpmux/race/start"]) { _ in notice.yield(()) }
        await hub.bind(try await mac.openChannel(service: "acpmux", args: [:]))
        let original = try #require(hub.connection)
        hub.onStall = { Issue.record("a race mutation tried to recover the channel") }

        let start = Task {
            let target = AgentRaceTarget(harness: "codex", model: "model-a")
            return try await source.startRace(prompt: "verify the task", candidates: [target, target], reviewer: target)
        }
        defer { start.cancel() }
        var requests = sent.makeAsyncIterator()
        _ = await requests.next()
        clock.advance(by: AcpmuxSessionSource.raceOperationTimeout)

        await #expect(throws: AgentFeatureUnavailable.self) { try await start.value }
        let races = try await source.races()
        #expect(races.map(\.id) == ["race-a"])
        #expect(calls.raceMethods == ["_acpmux/race/start", "_acpmux/race/list"])
        #expect(hub.connection === original)
        await hub.bind(nil)
    }

    private static func parentSource(_ hub: AcpmuxHub) -> AcpmuxSessionSource {
        let summary = AgentSessionSummary(id: "parent-a", name: "Parent", harness: "codex", agentName: "Codex",
                                         cwd: "/repo", workspaceTitle: "w", macName: "Mac")
        return hub.source(sessionID: "parent-a", summary: summary)
    }

    private static func isRefresh(_ event: AgentRaceEvent?) -> Bool {
        if case .refresh? = event { true } else { false }
    }

    private nonisolated static func race(
        id: String = "race-a", parent: String = "parent-a", state: String = "completed"
    ) -> JSONValue {
        .object([
            "id": .string(id), "parent": .string(parent), "prompt": .string("verify the task"),
            "state": .string(state), "reviewerSessionId": .string("reviewer-session"),
            "winnerId": .string("winner"), "reason": .string("verified result"),
            "createdAt": .number(100), "updatedAt": .number(200), "futureServerField": .bool(true),
            "candidates": .array([
                .object([
                    "id": .string("winner"), "state": .string("completed"), "sessionId": .string("winner-session"),
                    "target": .object(["harness": .string("codex"), "model": .string("model-a"), "effort": .string("high")]),
                    "cwd": .string("/repo"), "reply": .string("verified reply"),
                ]),
                .object([
                    "id": .string("failed"), "state": .string("failed"), "error": .string("provider refused"),
                    "target": .object(["harness": .string("claude"), "model": .string("model-b")]),
                ]),
            ]),
        ])
    }

    private nonisolated static func record(
        _ race: JSONValue, session: String, direction: String = "mux", kind: String = "race"
    ) -> JSONValue {
        .object([
            "sessionId": .string(session), "seq": .number(1), "dir": .string(direction),
            "kind": .string(kind), "msg": race,
        ])
    }

    // crash-allow: every access to the mutable request log holds lock.
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [JSONValue] = []

        func append(_ request: JSONValue) { lock.withLock { calls.append(request) } }
        var all: [JSONValue] { lock.withLock { calls } }
        var raceMethods: [String] {
            all.compactMap { $0["method"]?.stringValue }.filter { $0.hasPrefix("_acpmux/race/") }
        }
    }

    private nonisolated static func mac(
        _ requests: Requests? = nil, drop: Set<String> = [], onDrop: @escaping @Sendable (String) -> Void = { _ in }
    ) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            if let request = try? JSONDecoder().decode(JSONValue.self, from: data) { requests?.append(request) }
            if drop.contains(method) {
                onDrop(method)
                return []
            }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data {
                Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8)
            }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[]}"#)]
            case "_acpmux/attach":
                let params = object["params"] as? [String: Any]
                let session = params?["sessionId"] as? String ?? "parent-a"
                return [reply(#"{"session":{"sessionId":"\#(session)","status":"idle","pending":[]},"hasMore":false,"events":[]}"#)]
            case "_acpmux/race/list", "_acpmux/race/start", "_acpmux/race/cancel":
                let state = method == "_acpmux/race/start" ? "running" : method == "_acpmux/race/cancel" ? "cancelled" : "completed"
                let race = Self.race(state: state)
                let result: JSONValue = method == "_acpmux/race/list" ? .object(["races": .array([race])]) : race
                guard let encoded = try? JSONEncoder().encode(result), let text = String(data: encoded, encoding: .utf8) else { return [] }
                return [reply(text)]
            case "_test/notify":
                let params = object["params"] as? [String: Any]
                let events = params?["events"] as? [[String: Any]] ?? []
                return [reply("{}")] + events.compactMap { event in
                    try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "_acpmux/event", "params": event])
                }
            default: return [reply("{}")]
            }
        }
    }
}
