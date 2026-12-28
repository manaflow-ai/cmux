import CmuxNextBridge
import CmuxNextCompat
import Foundation

/// Wire request builders and capability helpers for ``AgentTurnStateFeed``.
/// Kept outside ``AgentTurnStateFeed`` so its request encoding, field projection, and
/// `_acpmux/usage` support stay compact and independently testable.
nonisolated enum AgentTurnStateWire {
    /// Sessions per `_acpmux/watch` / `_acpmux/sessions` page so acpmux uses keyset paging
    /// (`hub/page_first.rs`) and applies `fields` projection instead of 1 MB unprojected byte-pages.
    static let watchPageLimit = 200

    /// `initialize` capability of an acpmux that serves `_acpmux/usage` (only chats with
    /// `usageStats`, digest-cached with `known`, instead of scanning every session row).
    static let usageCapability = "session-usage-v1"

    /// Every top-level session summary field decoded by ``AgentWatchPage`` (`AgentTurnState`,
    /// `AgentWatchSessionFacts`, `AgentPeerRow`, `AgentTurnStates`, `AgentSessionIdentity`,
    /// `AgentChatDetail`, `AgentActivityLane`, `AgentTurnStateStore.startedBy`).
    /// Drops heavy unused blobs (`coldArchive`, `sessionReceipt`, `enforcement`, `mcpServers`,
    /// `tools`, `models`, `modes`, `configOptions`, `commands`, `usageLimits`, `lastTurn`,
    /// `close`, `approvedPlan`, `timeBreakdown`, `contextBreakdown`, etc.).
    static let watchFields: [String] = [
        "agentSessionId",
        "commandsRunning",
        "createdAt",
        "createdMs",
        "cwd",
        "displayName",
        "family",
        "formerNames",
        "gitBranch",
        "harness",
        "hasDraft",
        "icon",
        "indicator",
        "lane",
        "lastMessage",
        "lastPrompt",
        "model",
        "name",
        "peer",
        "preview",
        "pullRequests",
        "queued",
        "recentSubagents",
        "sessionId",
        "shortName",
        "spawnedBy",
        "stale",
        "startedBy",
        "status",
        "subagentNames",
        "subagentsRunning",
        "subagentsSeen",
        "tags",
        "title",
        "titleSource",
        "turn",
        "unread",
        "updatedAt",
        "updatedMs",
        "usageStats",
        "watching",
        "workingBelow",
        "workspaceId",
        "workspace_id",
    ]

    static let initializeLine = Data(
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientInfo":{"name":"cmux-next-turn-states","version":"1"},"clientCapabilities":{}}}"#.utf8
    ) + Data([0x0A])

    private static let watchFieldsJSON: String = {
        let quoted = watchFields.map { "\"\($0)\"" }.joined(separator: ",")
        return "[\(quoted)]"
    }()

    private static let watchEnabledLine = Data(
        #"{"jsonrpc":"2.0","id":2,"method":"_acpmux/watch","params":{"enabled":true,"limit":\#(watchPageLimit),"fields":\#(watchFieldsJSON)}}"#.utf8
    ) + Data([0x0A])

    private static let pageCursorPrefix = Array(
        #"{"jsonrpc":"2.0","id":4,"method":"_acpmux/sessions","params":{"limit":\#(watchPageLimit),"fields":\#(watchFieldsJSON),"cursor":"#.utf8
    )

    private static let usageRootLine = Data(
        #"{"jsonrpc":"2.0","id":3,"method":"_acpmux/sessions","params":{"usage":true,"limit":\#(watchPageLimit),"fields":["usageStats"]}}"#.utf8
    ) + Data([0x0A])

    private static let usageCursorPrefix = Array(
        #"{"jsonrpc":"2.0","id":3,"method":"_acpmux/sessions","params":{"usage":true,"limit":\#(watchPageLimit),"fields":["usageStats"],"cursor":"#.utf8
    )

    private static let usageAloneRootLine = Data(
        #"{"jsonrpc":"2.0","id":3,"method":"_acpmux/usage","params":{}}"#.utf8
    ) + Data([0x0A])

    private static let usageAloneKnownPrefix = Array(
        #"{"jsonrpc":"2.0","id":3,"method":"_acpmux/usage","params":{"known":"#.utf8
    )

    private static let requestSuffix: [UInt8] = [0x7D, 0x7D, 0x0A]

    private struct WatchFollowParams: Encodable {
        let enabled: Bool
        let limit: Int
        let fields: [String]
        let afterSeq: UInt64
        let listEpoch: String
    }

    private struct WatchFollowRequest: Encodable {
        let jsonrpc = "2.0"
        let id = 2
        let method = "_acpmux/watch"
        let params: WatchFollowParams
    }

    /// Whether an `initialize` result advertises `session-usage-v1`.
    static func hasUsageCapability(_ result: [String: Any]) -> Bool {
        let capabilities = ((result["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?["capabilities"] as? [Any]
        return capabilities?.contains { $0 as? String == usageCapability } == true
    }

    /// `initialize` (id 1) + `_acpmux/watch` (id 2). Usage (id 3) is sent once `initialize`
    /// answers so daemons advertising `session-usage-v1` serve compact `_acpmux/usage` instead
    /// of scanning every session row.
    static func watchRequest(_ watch: [String: Any]) -> Data {
        let watchLine = watchOnlyRequest(watch)
        var payload = Data()
        payload.reserveCapacity(initializeLine.count + watchLine.count)
        payload.append(initializeLine)
        payload.append(watchLine)
        return payload
    }

    /// `_acpmux/watch` alone (id 2), always carrying `limit` and `fields` so both initial reads
    /// and post-restart resets return slimmed keyset pages.
    static func watchOnlyRequest(_ params: [String: Any]) -> Data {
        if params.count == 1, params["enabled"] as? Bool == true {
            return watchEnabledLine
        }
        if params.count == 3, let enabled = params["enabled"] as? Bool,
           let afterSeq = params["afterSeq"] as? UInt64, let listEpoch = params["listEpoch"] as? String {
            let request = WatchFollowRequest(
                params: WatchFollowParams(enabled: enabled, limit: watchPageLimit, fields: watchFields,
                                          afterSeq: afterSeq, listEpoch: listEpoch)
            )
            var line = (try? JSONCoders.encode(request)) ?? Data()
            line.append(0x0A)
            return line
        }
        var enriched = params
        if enriched["limit"] == nil { enriched["limit"] = watchPageLimit }
        if enriched["fields"] == nil { enriched["fields"] = watchFields }
        let watch: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "_acpmux/watch", "params": enriched]
        var line = (try? JSONSerialization.data(withJSONObject: watch)) ?? Data()
        line.append(0x0A)
        return line
    }

    /// `_acpmux/sessions` follow-up page (id 4), projected to ``watchFields``.
    static func pageRequest(cursor: String) -> Data {
        cursorRequest(prefix: pageCursorPrefix, value: cursor)
    }

    /// `_acpmux/usage` (id 3): returns only chats carrying `usageStats` (or `{digest, unchanged: true}`).
    static func usageAloneRequest(known digest: String?) -> Data {
        guard let digest, !digest.isEmpty else { return usageAloneRootLine }
        return cursorRequest(prefix: usageAloneKnownPrefix, value: digest)
    }

    /// Fallback `_acpmux/sessions` usage page (id 3) for daemons without `session-usage-v1`,
    /// paged and projected to `usageStats` alone.
    static func usageRequest(cursor: String?) -> Data {
        guard let cursor else { return usageRootLine }
        return cursorRequest(prefix: usageCursorPrefix, value: cursor)
    }

    /// Decodes `_acpmux/usage`'s `{usage: {sessionId: usageStats}}` map into ``AgentChatDetail``.
    static func usageFromAlone(_ usage: [String: Any]) -> [String: AgentChatDetail] {
        var details: [String: AgentChatDetail] = [:]
        details.reserveCapacity(usage.count)
        for (id, stats) in usage {
            if let detail = AgentChatDetail.of(summary: ["usageStats": stats]), detail.hasUsage {
                details[id] = detail
            }
        }
        return details
    }

    private static func cursorRequest(prefix: [UInt8], value: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(prefix.count + value.utf8.count + 5)
        bytes.append(contentsOf: prefix)
        JSONCoders.appendJSONString(value, to: &bytes)
        bytes.append(contentsOf: requestSuffix)
        return Data(bytes)
    }
}
