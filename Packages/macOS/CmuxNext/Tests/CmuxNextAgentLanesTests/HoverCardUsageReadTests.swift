import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// The sidebar hover card's usage row (cmux#28773) reads the chat's `usageStats` from the app's
/// turn-state watch. A plain `_acpmux/watch` list carries acpmux's last usage pass, or none when
/// nothing asked since acpmux started, so the row stayed empty or stale. The watch now asks once
/// per connection with `usage: true` (`_acpmux/sessions`, id 3) and lays those numbers over the
/// chats it lists; each turn end then brings its own over `_acpmux/session_changed`.
@MainActor
struct HoverCardUsageReadTests {
    static let host = "install:hover-usage"

    static func line(_ object: [String: Any]) -> AgentTurnStateFeed.Message? {
        AgentTurnStateFeed.Message(line: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    static func page(_ sessions: [[String: Any]]) -> AgentTurnStateFeed.Message? {
        line(["jsonrpc": "2.0", "id": 2, "result": ["sessions": sessions]])
    }

    static func usage(_ sessions: [[String: Any]], next: String? = nil) -> AgentTurnStateFeed.Message? {
        var result: [String: Any] = ["sessions": sessions]
        if let next { result["nextCursor"] = next }
        return line(["jsonrpc": "2.0", "id": 3, "result": result])
    }

    static let stats: [String: Any] = ["contextTokens": 312_000, "contextWindow": 1_000_000, "costUsd24h": 1_420.5,
                                       "updatedAt": 1_761_800_000_000]

    static func chat(_ session: String) -> AgentSessionRef { AgentSessionRef(host: host, session: session, harness: "claude") }

    /// Each JSON request the watch sends when it connects.
    static func requests() -> [[String: Any]] {
        String(decoding: AgentTurnStateFeed.watchRequest(AgentListFollow().watchParams), as: UTF8.self).split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    @Test func theWatchConnectSendsProjectedWatchAndDefersUsageUntilInitialize() throws {
        let requests = Self.requests()
        #expect(requests.compactMap { $0["method"] as? String } == ["initialize", "_acpmux/watch"],
                "no unprojected _acpmux/sessions {usage:true} pipelined before initialize")
        let watch = try #require(requests.last)
        let params = try #require(watch["params"] as? [String: Any])
        #expect(params["usage"] == nil)
        #expect((params["limit"] as? NSNumber)?.intValue == AgentTurnStateWire.watchPageLimit)
        #expect(params["fields"] as? [String] == AgentTurnStateWire.watchFields)

        // Follow-up list pages (id 4) also stay paged and projected.
        let pageReq = try #require(
            try JSONSerialization.jsonObject(with: AgentTurnStateFeed.pageRequest(cursor: "k1.abc")) as? [String: Any]
        )
        let pageParams = try #require(pageReq["params"] as? [String: Any])
        #expect((pageParams["limit"] as? NSNumber)?.intValue == AgentTurnStateWire.watchPageLimit)
        #expect(pageParams["fields"] as? [String] == AgentTurnStateWire.watchFields)
        #expect(pageParams["cursor"] as? String == "k1.abc")

        // Compact `_acpmux/usage` (id 3) carries optional `known` digest; fallback `_acpmux/sessions` projects `usageStats`.
        let aloneReq = try #require(
            try JSONSerialization.jsonObject(with: AgentTurnStateFeed.usageAloneRequest(known: "dig-1")) as? [String: Any]
        )
        #expect(aloneReq["method"] as? String == "_acpmux/usage")
        #expect((aloneReq["params"] as? [String: Any])?["known"] as? String == "dig-1")

        let fallbackReq = try #require(
            try JSONSerialization.jsonObject(with: AgentTurnStateFeed.usageRequest(cursor: nil)) as? [String: Any]
        )
        let fallbackParams = try #require(fallbackReq["params"] as? [String: Any])
        #expect(fallbackParams["usage"] as? Bool == true)
        #expect((fallbackParams["limit"] as? NSNumber)?.intValue == AgentTurnStateWire.watchPageLimit)
        #expect(fallbackParams["fields"] as? [String] == ["usageStats"])
    }

    @Test func compactUsageReplyAppliesNumbersAndCachesUnchangedDigest() throws {
        let turns = AgentTurnStateStore()
        turns.localHost = Self.host
        let feed = AgentTurnStateFeed(socketPath: "/nonexistent/hover-usage.sock", turns: turns, lanes: AgentLaneStore())
        guard case .initialized(_, _, let usageAlone) = try #require(Self.line([
            "jsonrpc": "2.0", "id": 1,
            "result": ["_meta": ["acpmux": ["capabilities": [AgentTurnStateWire.usageCapability]]]],
        ])) else {
            Issue.record("initialize capability not decoded")
            return
        }
        #expect(usageAlone)

        feed.handle(try #require(Self.page([["sessionId": "s1", "status": "idle", "model": "claude-opus-5-5"]])))
        feed.handle(try #require(Self.line([
            "jsonrpc": "2.0", "id": 3,
            "result": ["digest": "ep-1-abc", "usage": ["s1": Self.stats, "not-listed": Self.stats]],
        ])))
        let detail = try #require(turns.detail(for: Self.chat("s1")))
        #expect(detail.contextTokens == 312_000)
        #expect(detail.costUsd24h == 1_420.5)
        #expect(turns.detail(for: Self.chat("not-listed")) == nil)

        // Digest-only reply without `usage` decodes as fallback; `unchanged: true` decodes as unchanged.
        guard case .usageUnchanged(let unchangedDigest) = try #require(Self.line([
            "jsonrpc": "2.0", "id": 3, "result": ["digest": "ep-1-abc", "unchanged": true],
        ])) else { Issue.record("unchanged reply not decoded"); return }
        #expect(unchangedDigest == "ep-1-abc")

        guard case .usageFallback = try #require(Self.line([
            "jsonrpc": "2.0", "id": 3, "result": ["digest": "ep-1-big"],
        ])) else { Issue.record("oversize digest-only reply should trigger fallback"); return }
    }

    @Test func projectedWatchRowShrinksRealisticSessionSummaryAndPreservesDecodedPage() throws {
        let full: [String: Any] = [
            "sessionId": "s1",
            "qualifiedSessionId": "local/s1",
            "name": "claude-sr2-9",
            "harness": "claude-code",
            "family": "claude",
            "cwd": "/Users/cmux/worktrees/cmux",
            "status": "running",
            "indicator": "working",
            "unread": false,
            "updatedAt": 1_760_000_001_000,
            "createdAt": 1_760_000_000_000,
            "lastSeq": 420,
            "model": "claude-opus-4-6",
            "title": "Slim session scans",
            "titleSource": "generated",
            "lane": ["state": "working", "since": 1_760_000_000_000, "title": "Slim session scans"],
            "turn": ["startedAt": 1_760_000_000_500, "prompt": "Investigate scans"],
            "tags": ["archived": false],
            // Heavy fields unused by AgentWatchPage:
            "coldArchive": ["archivedAt": 1_760_000_000_000, "messages": 80, "last": [String(repeating: "archive ", count: 120)]],
            "sessionReceipt": ["hostId": "local", "muxSessionId": "s1", "generation": 1, "agentSessionId": "a1"],
            "enforcement": ["mode": "strict", "rules": ["allow:read", "ask:write"], "detail": String(repeating: "e", count: 500)],
            "mcpServers": (0..<12).map { ["name": "srv-\($0)", "status": "connected", "tools": ["t1", "t2", "t3", "t4"]] },
            "approvedPlan": ["title": "Plan", "markdown": String(repeating: "# Step\nDetails here\n", count: 80)],
            "timeBreakdown": ["modelMs": 120_000, "toolsMs": 45_000, "idleMs": 9_000, "samples": Array(repeating: 123, count: 100)],
            "contextBreakdown": ["system": 40_000, "tools": 30_000, "messages": 50_000, "detail": String(repeating: "c", count: 400)],
            "usageLimits": ["windows": [["id": "5h", "usedPercent": 42, "resetsAt": 1_760_010_000_000]]],
            "lastTurn": ["status": "completed", "errorText": String(repeating: "x", count: 300)],
        ]
        let kept = Set(AgentTurnStateWire.watchFields).union(["qualifiedSessionId", "lastSeq"])
        let projected = full.filter { kept.contains($0.key) }

        let fullBytes = try JSONSerialization.data(withJSONObject: full).count
        let projectedBytes = try JSONSerialization.data(withJSONObject: projected).count
        #expect(projectedBytes * 5 < fullBytes, "expected >5x shrink: full=\(fullBytes)B projected=\(projectedBytes)B")

        let pageFull = AgentWatchPage(result: ["sessions": [full]])
        let pageProj = AgentWatchPage(result: ["sessions": [projected]])
        #expect(pageFull.states == pageProj.states)
        #expect(pageFull.titles == pageProj.titles)
        #expect(pageFull.details == pageProj.details)
        #expect(pageFull.lanes == pageProj.lanes)
        #expect(pageFull.censusRows == pageProj.censusRows)
    }

    @Test func theUsageReadFillsTheCardsNumbersAndKeepsTheRest() throws {
        let turns = AgentTurnStateStore()
        turns.localHost = Self.host
        let feed = AgentTurnStateFeed(socketPath: "/nonexistent/hover-usage.sock", turns: turns, lanes: AgentLaneStore())
        // The watch's list: acpmux has read no usage since it started.
        feed.handle(try #require(Self.page([["sessionId": "s1", "status": "idle", "model": "claude-opus-5-5"]])))
        #expect(turns.detail(for: Self.chat("s1"))?.costUsd24h == nil)

        feed.handle(try #require(Self.usage([["sessionId": "s1", "model": "claude-opus-5-5", "usageStats": Self.stats],
                                             ["sessionId": "not-listed", "usageStats": Self.stats]])))
        let detail = try #require(turns.detail(for: Self.chat("s1")))
        #expect(detail.contextTokens == 312_000)
        #expect(detail.contextWindow == 1_000_000)
        #expect(detail.costUsd24h == 1_420.5)
        #expect(detail.model == "claude-opus-5-5")
        // A chat the watch never listed gets nothing from the read.
        #expect(turns.detail(for: Self.chat("not-listed")) == nil)
    }

    @Test func aUsageReadThatAnswersBeforeTheWatchsListStillCounts() throws {
        let turns = AgentTurnStateStore()
        turns.localHost = Self.host
        let feed = AgentTurnStateFeed(socketPath: "/nonexistent/hover-usage.sock", turns: turns, lanes: AgentLaneStore())
        feed.handle(try #require(Self.usage([["sessionId": "s1", "usageStats": Self.stats]])))
        feed.handle(try #require(Self.page([["sessionId": "s1", "status": "idle", "model": "m"]])))
        #expect(turns.detail(for: Self.chat("s1"))?.costUsd24h == 1_420.5)
        #expect(turns.detail(for: Self.chat("s1"))?.model == "m")
    }

    @Test func aUsagePageNamesItsNextCursor() throws {
        guard case .usage(let numbers, let next) = try #require(Self.usage([["sessionId": "s1", "usageStats": Self.stats],
                                                                             ["sessionId": "s2", "status": "idle"]],
                                                                            next: "c2")) else {
            Issue.record("an id 3 reply is a usage page")
            return
        }
        #expect(next == "c2")
        #expect(Set(numbers.keys) == ["s1"], "a chat with no usage read is left out")
        let following = String(decoding: AgentTurnStateFeed.usageRequest(cursor: "c2"), as: UTF8.self)
        let request = try #require(try JSONSerialization.jsonObject(with: Data(following.utf8)) as? [String: Any])
        #expect((request["params"] as? [String: Any])?["cursor"] as? String == "c2")
        #expect((request["params"] as? [String: Any])?["usage"] as? Bool == true)
    }
}
