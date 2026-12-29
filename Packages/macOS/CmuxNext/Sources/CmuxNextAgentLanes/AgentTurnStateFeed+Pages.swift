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
    /// The most later pages one watch result follows (200 × 200 = 40,000 sessions).
    static let watchPages = 200

    /// Fallback `_acpmux/sessions` usage page (id 3) projected to `usageStats`.
    static func usageRequest(cursor: String?) -> Data { AgentTurnStateWire.usageRequest(cursor: cursor) }

    /// `_acpmux/usage` (id 3) for daemons advertising `session-usage-v1`.
    static func usageAloneRequest(known digest: String? = nil) -> Data { AgentTurnStateWire.usageAloneRequest(known: digest) }

    /// `_acpmux/sessions` follow-up page (id 4) projected to ``AgentTurnStateWire/watchFields``.
    static func pageRequest(cursor: String) -> Data { AgentTurnStateWire.pageRequest(cursor: cursor) }
}
