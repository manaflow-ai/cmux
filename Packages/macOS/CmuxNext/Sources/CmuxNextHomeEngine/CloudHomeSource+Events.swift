import CmuxHomeCore
import CmuxNextDaemon
import CmuxNextHomeModel
import Foundation

nonisolated extension CloudHomeSource {
    // MARK: Events

    func apply(_ changed: CloudConversationChanged) {
        let id = ConversationID(changed.conversation)
        publish { state in
            guard let identity = state.identity, state.known(id) else { return nil }
            var message: Message?
            var reader: ParticipantID?
            var seq: UInt64?
            var kind = "unknown"
            switch changed.change {
            case .message(let wire): message = CloudHomeMapping.message(wire, identity: identity); kind = "message"
            case .messageUpdated(let wire): message = CloudHomeMapping.message(wire, identity: identity); kind = "messageUpdated"
            case .readCursor(let participant, let cursor): reader = identity.toHome(participant); seq = cursor; kind = "readCursor"
            case .conversation: kind = "conversation"
            case .unknown: break
            }
            let head = state.heads[id]
            let request = CloudHomeChangedRequest(
                change: kind, known: true, mayShow: state.mayShow(id), rev: changed.rev,
                head: head.map { head in
                    CloudHomeChangedRequest.Head(lastSeq: head.lastSeq, rev: head.rev, updatedAt: head.updatedAt.timeIntervalSince1970,
                                                 readCursor: reader.flatMap { head.readCursors[$0] })
                },
                message: message.map { .init(seq: $0.seq, createdAt: $0.createdAt.timeIntervalSince1970) }, seq: seq)
            // The rules (`cloud_home.changed`, cmux-home-rules `cloud_home/events.rs`) say what the head becomes.
            guard let reply: CloudHomeChangedReply = try? HomeRules.call("cloud_home.changed", request), reply.action != "drop"
            else { return nil }
            if reply.replaceHead, case .conversation(let wire) = changed.change {
                state.heads[id] = CloudHomeMapping.summary(wire, identity: identity)
            } else if var head, let patch = reply.patch {
                if let lastSeq = patch.lastSeq { head.lastSeq = lastSeq }
                if patch.lastMessage, let message { head.lastMessage = message }
                if let updatedAt = patch.updatedAt { head.updatedAt = Date(timeIntervalSince1970: updatedAt) }
                if let cursor = patch.readCursor, let reader { head.readCursors[reader] = cursor }
                head.rev = patch.rev
                state.heads[id] = head
            }
            if reply.action == "message", let message { return .message(message, rev: changed.rev) }
            guard let summary = state.joined(id) else { return nil }
            return .conversationChanged(summary, stream: .conversation(id), rev: changed.rev)
        }
    }

    func apply(_ resynced: CloudConversationResynced) {
        let id = ConversationID(resynced.conversation)
        publish { state in
            // UserDO owns inbox membership: a stream never lists a removed conversation again.
            guard let identity = state.identity, state.mayShow(id) else { return nil }
            let summary = CloudHomeMapping.summary(resynced.summary, identity: identity)
            state.heads[id] = summary
            return .conversationPage(ConversationPage(conversation: state.joined(id) ?? summary,
                                                      messages: resynced.messages.map { CloudHomeMapping.message($0, identity: identity) }))
        }
    }

    /// UserDO's inbox events list conversations the account has not seen
    /// yet, so they are not limited to known ones. A previous account's late
    /// inbox event leaves with the next inbox list (an entry that list does
    /// not have is removed, here and in the router's merged inbox).
    func apply(_ changed: CloudInboxChanged) {
        var missing: [ConversationID] = []
        var unlisted: [ConversationID] = []
        var commands: (any CloudConversationCommands)?
        var generation: UInt64 = 0
        for entry in changed.entries {
            let id = ConversationID(entry.conversation)
            publish { state in
                guard state.identity != nil else { return nil }
                state.touched[id] = max(state.touched[id] ?? 0, changed.seq)
                generation = state.generation
                commands = state.commands
                state.inboxRev += 1
                state.created.remove(id)
                guard entry.isListed else {
                    state.entries[id] = nil
                    state.removed.insert(id)
                    if state.forget(id) { unlisted.append(id) }
                    return .conversationRemoved(id, inboxRev: state.inboxRev)
                }
                state.entries[id] = entry
                state.removed.remove(id)
                state.closed.remove(id)
                if state.needsHead(id) { missing.append(id) }
                return state.joined(id).map { .conversationChanged($0, stream: .inbox, rev: state.inboxRev) }
            }
        }
        unsubscribe(unlisted, commands: commands)
        hydrate(missing, generation: generation)
    }

    func apply(_ report: CloudSubscriptionState) {
        let id = report.conversation.map { ConversationID($0) }
        let request = state.withLock { state in
            CloudHomeReportRequest(state: report.state, scope: report.scope, conversation: report.conversation,
                                   subscribed: id.map { state.targets[$0] != nil } ?? false)
        }
        // `cloud_home.report`: a disconnect leaves intents waiting for the cloud, a live socket proves it
        // reachable, and a conversation's socket the owner closed (forbidden: the user is no longer a
        // participant) is dropped while the inbox removes the conversation.
        let reply: CloudHomeReportReply = (try? HomeRules.call("cloud_home.report", request))
            ?? CloudHomeReportReply(degraded: report.state == "disconnected", reached: report.state == "live", target: "none")
        if reply.degraded { state.withLock { $0.degraded = true } }
        if reply.reached { reached() }
        guard let id, reply.target != "none" else { return }
        state.withLock { state in
            guard state.targets[id] != nil else { return }
            if reply.target == "close" {
                state.targets[id] = nil
                state.recent.removeAll { $0 == id }
                state.closed.insert(id)
            } else {
                state.targets[id] = CloudHomeState.Target(state: report.state, fromEvent: true)
            }
        }
    }
}

/// `cloud_home.changed`'s wire (cmux-home-rules `cloud_home/events.rs`).
nonisolated struct CloudHomeChangedRequest: Encodable {
    struct Head: Encodable {
        let lastSeq: UInt64
        let rev: UInt64
        let updatedAt: Double
        let readCursor: UInt64?
    }
    struct Message: Encodable {
        let seq: UInt64
        let createdAt: Double
    }
    let change: String
    let known: Bool
    let mayShow: Bool
    let rev: UInt64
    let head: Head?
    let message: Message?
    let seq: UInt64?
}

nonisolated struct CloudHomeChangedReply: Decodable {
    struct Patch: Decodable {
        let lastSeq: UInt64?
        let lastMessage: Bool
        let updatedAt: Double?
        let rev: UInt64
        let readCursor: UInt64?
    }
    let action: String
    let patch: Patch?
    let replaceHead: Bool
}

/// `cloud_home.report`'s wire.
nonisolated struct CloudHomeReportRequest: Encodable {
    let state: String
    let scope: String
    let conversation: String?
    let subscribed: Bool
}

nonisolated struct CloudHomeReportReply: Decodable {
    let degraded: Bool
    let reached: Bool
    let target: String
}
