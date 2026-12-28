import CmuxNextCompat
public import CmuxNextAgentActivity
public import CmuxNextBridge
import Foundation

/// One page of the watch's session list, decoded off the main actor. acpmux sends a list too
/// large for one message in pages by size (`hub/session_pages.rs`), the first as the watch's
/// result and each with the `nextCursor` of the rest; the feed reads the rest with
/// `_acpmux/sessions {cursor}` (``AgentTurnStateFeed/pageRequest(cursor:)``) and lays each page
/// over the first, so a chat past the first page has its state too.
public nonisolated struct AgentWatchPage: Sendable {
    public var states = AgentTurnStates()
    public var lastMessages: [String: String] = [:]
    public var muted: Set<String> = []
    public var titles: [String: String] = [:]
    public var generatedTitles: [String: String] = [:]
    public var details: [String: AgentChatDetail] = [:]
    public var lanes: [String: AgentActivityLane] = [:]
    public var startedBy: [String: String] = [:]
    public var sessionNames: [String: String] = [:]
    /// Each session's identity (acpmux `displayName`, `formerNames`, `icon`), when it has one.
    public var identities: [String: AgentSessionIdentity] = [:]
    /// Each peer's row of a session id (chats of other machines), by session id, then by peer.
    public var peers: [String: [String: AgentPeerRow]] = [:]
    /// Active/draft local session facts for the live Update When Idle census.
    public var censusRows: [String: AgentWatchSessionFacts] = [:]
    /// Where the rest of the list starts; nil on its last page.
    public var next: String?
    /// The list position the watch's first page is current to, and its daemon run
    /// (``AgentListFollow``); nil from an acpmux that stamps none, and on a later page.
    public var listSeq: UInt64?
    public var listEpoch: String?

    public init() {}

    /// The page in a `_acpmux/watch` or `_acpmux/sessions` result (single pass over `sessions`).
    public init(result: [String: Any]) {
        if let rawSessions = result["sessions"] as? [Any], !rawSessions.isEmpty {
            let count = rawSessions.count
            var stateMap: [String: AgentTurnState] = [:]
            stateMap.reserveCapacity(count)
            lastMessages.reserveCapacity(count)
            titles.reserveCapacity(count)
            generatedTitles.reserveCapacity(count)
            details.reserveCapacity(count)
            lanes.reserveCapacity(count)
            sessionNames.reserveCapacity(count)
            for item in rawSessions {
                guard let summary = item as? [String: Any], let id = summary["sessionId"] as? String else { continue }
                let hasPeer = summary["peer"] != nil
                if !hasPeer {
                    stateMap[id] = AgentTurnState.of(summary: summary)
                    if let facts = AgentWatchSessionFacts.of(summary: summary) { censusRows[id] = facts }
                } else if let row = AgentPeerRow.of(summary: summary) {
                    peers[id, default: [:]][row.name] = row
                }
                if let text = AgentTurnStates.lastMessage(summary) { lastMessages[id] = text }
                if AgentTurnStates.muted(summary) { muted.insert(id) }
                let name = AgentTurnStates.sessionName(summary)
                if let name { sessionNames[id] = name }
                let identity = AgentSessionIdentity.of(summary: summary)
                if let identity { identities[id] = identity }
                let (title, generated) = AgentTurnStates.titlePair(summary, identity: identity, sessionName: name)
                if let title { titles[id] = title }
                if let generated { generatedTitles[id] = generated }
                if let detail = AgentChatDetail.of(summary: summary) { details[id] = detail }
                if let lane = AgentActivityLane.of(summary: summary, id: id) { lanes[id] = lane }
                if let parent = AgentTurnStateStore.startedBy(summary: summary) { startedBy[id] = parent }
            }
            states = AgentTurnStates(states: stateMap)
        }
        next = (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        listSeq = Self.listSeq(result["listSeq"])
        listEpoch = result["listEpoch"] as? String
    }

    /// Lays `later`, the next page of the same list, over this one (the list's position is the
    /// first page's).
    public mutating func merge(_ later: AgentWatchPage) {
        states.merge(later.states)
        lastMessages.merge(later.lastMessages) { $1 }
        muted.formUnion(later.muted)
        titles.merge(later.titles) { $1 }
        generatedTitles.merge(later.generatedTitles) { $1 }
        details.merge(later.details) { $1 }
        lanes.merge(later.lanes) { $1 }
        startedBy.merge(later.startedBy) { $1 }
        sessionNames.merge(later.sessionNames) { $1 }
        identities.merge(later.identities) { $1 }
        peers.merge(later.peers) { $0.merging($1) { $1 } }
        censusRows.merge(later.censusRows) { $1 }
        next = later.next
    }
}

extension AgentTurnStateFeed {
    /// The most later pages one watch result follows (byte-sized pages: far past any real list).
    static let watchPages = 200

    private nonisolated static let usageRootLine = Data(
        #"{"jsonrpc":"2.0","id":3,"method":"_acpmux/sessions","params":{"usage":true}}"#.utf8
    ) + Data([0x0A])
    private nonisolated static let usageCursorPrefix = Array(
        #"{"jsonrpc":"2.0","id":3,"method":"_acpmux/sessions","params":{"usage":true,"cursor":"#.utf8
    )
    private nonisolated static let pageCursorPrefix = Array(
        #"{"jsonrpc":"2.0","id":4,"method":"_acpmux/sessions","params":{"cursor":"#.utf8
    )
    private nonisolated static let requestSuffix: [UInt8] = [0x7D, 0x7D, 0x0A]

    /// `_acpmux/sessions` with `usage: true` (id 3), from `cursor` on: acpmux reads each chat's
    /// harness records first (one pass at most every 5 s, waited for at most 750 ms) instead of
    /// answering the last pass's numbers, or none when nothing asked since it started. The watch's
    /// own list carries only those, so the hover card's usage row stayed empty or stale. Asked
    /// once each time the watch (re)connects, never on a timer: after it, each chat's turn end
    /// brings its own fresh numbers over `_acpmux/session_changed`.
    static func usageRequest(cursor: String?) -> Data {
        guard let cursor else { return usageRootLine }
        return cursorRequest(prefix: usageCursorPrefix, cursor: cursor)
    }

    /// `_acpmux/sessions` from `cursor` on (id 4): the rest of a watch result too large for one
    /// message, as an acpmux peer link reads it (`peer.rs` `watch_pages`).
    static func pageRequest(cursor: String) -> Data {
        cursorRequest(prefix: pageCursorPrefix, cursor: cursor)
    }

    private static func cursorRequest(prefix: [UInt8], cursor: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(prefix.count + cursor.utf8.count + 5)
        bytes.append(contentsOf: prefix)
        JSONCoders.appendJSONString(cursor, to: &bytes)
        bytes.append(contentsOf: requestSuffix)
        return Data(bytes)
    }
}
