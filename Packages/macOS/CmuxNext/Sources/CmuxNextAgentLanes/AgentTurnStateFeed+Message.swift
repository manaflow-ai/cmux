public import CmuxNextAgentActivity
public import CmuxNextBridge
import Foundation

extension AgentTurnStateFeed {
    /// One decoded line of the watch (decoded off the main actor).
    nonisolated enum Message: Sendable {
        /// A page of the watch result: every session's state, last message and the muted sessions;
        /// `continued` for a later page of a result too large for one message (id 4).
        case page(AgentWatchPage, continued: Bool = false)
        /// One `_acpmux/session_changed`: the session's new state (nil: none, or purged), last
        /// message and mute, the session that started it (nil for a root, or purged), whether this
        /// acpmux deleted it (``deletesSession(_:)``), and for a session of an acpmux peer, that
        /// peer and whether its row went stale (the peer dropped); nil for a purged one. `peerRow` is
        /// that peer's row of the session, nil when the peer purged it.
        /// `listSeq`: the list position it took (nil from an acpmux that stamps none).
        case change(session: String, state: AgentTurnState?, lastMessage: String?, muted: Bool, title: String?,
                    generatedTitle: String?, detail: AgentChatDetail?, lane: AgentActivityLane?, startedBy: String?,
                    deleted: Bool = false, peer: (name: String, stale: Bool)? = nil, sessionName: String? = nil,
                    peerRow: (name: String, row: AgentPeerRow?)? = nil, listSeq: UInt64? = nil, identity: AgentSessionIdentity? = nil,
                    census: AgentWatchSessionFacts? = nil)
        /// A page of the usage read (id 3): each listed chat's usage numbers that acpmux read, and
        /// the cursor of the next page (nil: the last).
        case usage([String: AgentChatDetail], next: String?)
        /// `_acpmux/usage` (id 3, `session-usage-v1`): only chats carrying `usageStats`, and the digest.
        case usageAlone([String: AgentChatDetail], digest: String?)
        /// `_acpmux/usage` (id 3) answered `{digest, unchanged: true}` matching the cached digest.
        case usageUnchanged(digest: String?)
        /// `_acpmux/usage` (id 3) answered `{digest}` alone or errored: fall back to projected `_acpmux/sessions`.
        case usageFallback
        /// One `_acpmux/peer_state_changed`: peer `peer`'s link is now `state` (connected,
        /// connecting, degraded, reconnecting or offline; a removed peer's last is offline).
        case peerState(peer: String, state: String)
        /// acpmux refused a list page (id 2 or 4): it paces list reads (`list.paced`).
        case pageRefused
        /// acpmux answered a list page (id 2 or 4) with any other error (bad params, a cursor it no
        /// longer knows): asking the same page again fails the same way, so the watch starts over.
        case pageFailed
        /// The `initialize` result (id 1): whether acpmux follows a list cursor and serves idle facts.
        case initialized(follows: Bool, idleFacts: Bool = false, usageAlone: Bool = false)
        /// A follow's reply (id 2, ``AgentWatchFollow``).
        case follow(AgentWatchFollow)
        /// `_acpmux/lagged` with no `sessionIds` (acpmux sends `{dropped}`, `server/fanout.rs`;
        /// `{watch: true}` too): acpmux dropped pushes of the watch.
        case lagged

        /// A pending push of a chat (or of a peer's row of it) is replaced by a newer one of the
        /// same: each carries the chat's whole row. A purge is never replaced, nor anything else.
        @Sendable static func key(_ message: Message) -> String? {
            guard case .change(let session, _, _, _, _, _, _, _, _, let deleted, _, _, let peerRow, _, _, _) = message, !deleted else {
                return nil
            }
            return session + "\u{0}" + (peerRow?.name ?? "")
        }

        init?(line: Data) {
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
            let id = (message["id"] as? NSNumber)?.intValue
            if id == 1, let result = message["result"] as? [String: Any] {
                self = .initialized(follows: AgentListFollow.follows(result),
                                    idleFacts: AgentWatchSessionFacts.hasIdleFactsCapability(result),
                                    usageAlone: AgentTurnStateWire.hasUsageCapability(result))
            } else if id == 2, let result = message["result"] as? [String: Any], let follow = AgentWatchFollow(result: result) {
                self = .follow(follow)
            } else if id == 2 || id == 4, let result = message["result"] as? [String: Any] {
                self = .page(AgentWatchPage(result: result), continued: id == 4)
            } else if id == 2 || id == 4, let error = message["error"] {
                let reason = ((error as? [String: Any])?["data"] as? [String: Any])?["reason"] as? String
                self = reason == "list.paced" ? .pageRefused : .pageFailed
            } else if id == 3, let result = message["result"] as? [String: Any] {
                if result["sessions"] != nil {
                    let next = (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    self = .usage(AgentChatDetail.details(result).filter(\.value.hasUsage), next: next)
                } else if result["unchanged"] as? Bool == true {
                    self = .usageUnchanged(digest: result["digest"] as? String)
                } else if let map = result["usage"] as? [String: Any] {
                    self = .usageAlone(AgentTurnStateWire.usageFromAlone(map), digest: result["digest"] as? String)
                } else {
                    self = .usageFallback
                }
            } else if id == 3, message["error"] != nil {
                self = .usageFallback
            } else if message["method"] as? String == "_acpmux/session_changed", let params = message["params"] as? [String: Any],
                      let change = AgentTurnStates.change(params) {
                let purged = params["kind"] as? String == "purged"
                let summary = purged ? nil : params["session"] as? [String: Any]
                self = .change(session: change.session, state: change.state, lastMessage: change.lastMessage, muted: change.muted,
                               title: change.title, generatedTitle: change.generatedTitle,
                               detail: (params["session"] as? [String: Any]).flatMap(AgentChatDetail.of(summary:)),
                               lane: summary.flatMap { AgentActivityLane.of(summary: $0, id: change.session) },
                               startedBy: summary.flatMap(AgentTurnStateStore.startedBy(summary:)),
                               deleted: AgentTurnStateFeed.deletesSession(params),
                               peer: (params["peer"] as? String).flatMap { name in
                                   summary.map { (name: name, stale: $0["stale"] as? Bool == true) }
                               }, sessionName: change.sessionName,
                               // Only a purge removes a peer row (that peer's session id left); any other
                               // change of the peer's session is its row, named by the push's `peer`.
                               peerRow: (params["peer"] as? String).flatMap { name -> (name: String, row: AgentPeerRow?)? in
                                   purged ? (name: name, row: nil)
                                       : summary.map { (name: name, row: AgentPeerRow.of(summary: $0, peer: name)) }
                               }, listSeq: AgentWatchPage.listSeq(params["listSeq"]), identity: change.identity,
                               census: summary.flatMap(AgentWatchSessionFacts.of(summary:)))
            } else if message["method"] as? String == "_acpmux/peer_state_changed", let params = message["params"] as? [String: Any],
                      let peer = params["peer"] as? String, !peer.isEmpty, let state = params["state"] as? String {
                self = .peerState(peer: peer, state: state)
            } else if message["method"] as? String == "_acpmux/lagged",
                      (message["params"] as? [String: Any])?["sessionIds"] == nil {
                self = .lagged
            } else {
                return nil
            }
        }

        /// The lane of every session of a watch result (this Mac's and its acpmux peers').
        static func lanes(_ result: [String: Any]) -> [String: AgentActivityLane] {
            var lanes: [String: AgentActivityLane] = [:]
            for summary in (result["sessions"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }) {
                if let lane = AgentActivityLane.of(summary: summary) { lanes[lane.id] = lane }
            }
            return lanes
        }
    }
}
