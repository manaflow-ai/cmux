public import CmuxHomeCore
import Foundation
internal import CmuxNextHomeModel

/// `HomeSourceRouter`'s bookkeeping on the wire of Rust's `inbox.router_*` ops (cmux-home-rules
/// `inbox/router.rs`): which owner each conversation routes to, the merged connection and the
/// inbox revisions. Swift keeps the payloads; an event names ids, an effect names what to publish.
nonisolated enum HomeRouterRules {
    /// `router::State`.
    struct State: Codable, Equatable, Sendable {
        var owners: [String: ConversationSummary.Owner] = [:]
        var cloudListed: Set<String> = []
        var inboxRev: Revision = 0
        var cloudAccount: String?
        var cloudAccountSeen = false
        var localParticipants: Set<String> = []
        var localConnection = "connecting"
        var cloudConnection: String?
        var lastConnection: String?
    }

    /// `router::Summary`.
    struct Summary: Encodable, Sendable {
        var id: String
        var participants: [String]

        init(_ summary: ConversationSummary) {
            id = summary.id.rawValue
            participants = summary.participants.map(\.id.rawValue)
        }
    }

    /// `router::Event`.
    enum Event: Encodable, Sendable {
        case localConnection(String)
        case localInbox(conversations: [Summary], me: String, cloud: [String])
        case localChanged(summary: Summary, owner: ConversationSummary.Owner)
        case localOther
        case cloudConnection(String)
        case cloudInbox(ids: [String], account: String?)
        case cloudInboxChanged(id: String)
        case cloudRemoved(id: String)
        case cloudListed(id: String)
        case cloudOther
        case merge(local: [String], cloud: [String])
        case pageOwner(id: String, owner: ConversationSummary.Owner)
        case created(id: String)
        case lookup(id: String, listed: [String])

        private enum Key: String, CodingKey {
            case kind, connection, conversations, me, cloud, summary, owner, ids, account, id, local, listed
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            switch self {
            case .localConnection(let connection):
                try c.encode("localConnection", forKey: .kind)
                try c.encode(connection, forKey: .connection)
            case .localInbox(let conversations, let me, let cloud):
                try c.encode("localInbox", forKey: .kind)
                try c.encode(conversations, forKey: .conversations)
                try c.encode(me, forKey: .me)
                try c.encode(cloud, forKey: .cloud)
            case .localChanged(let summary, let owner):
                try c.encode("localChanged", forKey: .kind)
                try c.encode(summary, forKey: .summary)
                try c.encode(owner, forKey: .owner)
            case .localOther:
                try c.encode("localOther", forKey: .kind)
            case .cloudConnection(let connection):
                try c.encode("cloudConnection", forKey: .kind)
                try c.encode(connection, forKey: .connection)
            case .cloudInbox(let ids, let account):
                try c.encode("cloudInbox", forKey: .kind)
                try c.encode(ids, forKey: .ids)
                try c.encode(account, forKey: .account)
            case .cloudInboxChanged(let id):
                try c.encode("cloudInboxChanged", forKey: .kind)
                try c.encode(id, forKey: .id)
            case .cloudRemoved(let id):
                try c.encode("cloudRemoved", forKey: .kind)
                try c.encode(id, forKey: .id)
            case .cloudListed(let id):
                try c.encode("cloudListed", forKey: .kind)
                try c.encode(id, forKey: .id)
            case .cloudOther:
                try c.encode("cloudOther", forKey: .kind)
            case .merge(let local, let cloud):
                try c.encode("merge", forKey: .kind)
                try c.encode(local, forKey: .local)
                try c.encode(cloud, forKey: .cloud)
            case .pageOwner(let id, let owner):
                try c.encode("pageOwner", forKey: .kind)
                try c.encode(id, forKey: .id)
                try c.encode(owner, forKey: .owner)
            case .created(let id):
                try c.encode("created", forKey: .kind)
                try c.encode(id, forKey: .id)
            case .lookup(let id, let listed):
                try c.encode("lookup", forKey: .kind)
                try c.encode(id, forKey: .id)
                try c.encode(listed, forKey: .listed)
            }
        }
    }

    /// `router::Effect`.
    enum Effect: Decodable, Equatable, Sendable {
        case connection(String)
        case ownerRecovered
        case inbox(rev: Revision)
        case removed(id: String, rev: Revision)
        case changed(id: String, rev: Revision)
        case passThrough
        case owner(ConversationSummary.Owner)

        private enum Key: String, CodingKey { case kind, connection, rev, id, owner }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            switch try c.decode(String.self, forKey: .kind) {
            case "connection": self = .connection(try c.decode(String.self, forKey: .connection))
            case "ownerRecovered": self = .ownerRecovered
            case "inbox": self = .inbox(rev: try c.decode(Revision.self, forKey: .rev))
            case "removed": self = .removed(id: try c.decode(String.self, forKey: .id), rev: try c.decode(Revision.self, forKey: .rev))
            case "changed": self = .changed(id: try c.decode(String.self, forKey: .id), rev: try c.decode(Revision.self, forKey: .rev))
            case "passThrough": self = .passThrough
            case "owner": self = .owner(try c.decode(ConversationSummary.Owner.self, forKey: .owner))
            case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown effect \(kind)")
            }
        }
    }

    /// `router::Intent`: a `HomeOp` as `submit` routes it.
    enum Intent: Encodable, Sendable {
        case createGroup(ids: [String], invites: Int)
        case startConversation, invite, openDirect, createChief
        case other(conversation: String?)

        init(_ op: HomeOp) {
            switch op {
            case .createGroup(_, let ids, let invites): self = .createGroup(ids: ids.map(\.rawValue), invites: invites.count)
            case .startConversation: self = .startConversation
            case .invite: self = .invite
            case .openDirect: self = .openDirect
            case .createChief: self = .createChief
            default: self = .other(conversation: op.conversation?.rawValue)
            }
        }

        private enum Key: String, CodingKey { case kind, ids, invites, conversation }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            switch self {
            case .createGroup(let ids, let invites):
                try c.encode("createGroup", forKey: .kind)
                try c.encode(ids, forKey: .ids)
                // Rust reads only whether there are any (a local channel has none).
                try c.encode(Array(repeating: "invite", count: invites), forKey: .invites)
            case .startConversation: try c.encode("startConversation", forKey: .kind)
            case .invite: try c.encode("invite", forKey: .kind)
            case .openDirect: try c.encode("openDirect", forKey: .kind)
            case .createChief: try c.encode("createChief", forKey: .kind)
            case .other(let conversation):
                try c.encode("other", forKey: .kind)
                try c.encodeIfPresent(conversation, forKey: .conversation)
            }
        }
    }

    /// `router::Route`.
    enum Route: Decodable, Equatable, Sendable {
        case local, cloud
        case byOwner(String)

        private enum Key: String, CodingKey { case kind, conversation }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            switch try c.decode(String.self, forKey: .kind) {
            case "local": self = .local
            case "cloud": self = .cloud
            case "byOwner": self = .byOwner(try c.decode(String.self, forKey: .conversation))
            case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown route \(kind)")
            }
        }
    }

    /// A `HomeConnection` on the wire: its case name, and an offline one's moment (its exact
    /// bits, so two offline states compare as `HomeConnection` does).
    static func wire(_ connection: HomeConnection) -> String {
        switch connection {
        case .connecting: "connecting"
        case .online: "online"
        case .offline(let since): "offline@\(since.timeIntervalSinceReferenceDate.bitPattern)"
        }
    }

    /// The `HomeConnection` that ``wire(_:)`` wrote.
    static func connection(_ wire: String) -> HomeConnection {
        switch wire {
        case "online": return .online
        case "connecting": return .connecting
        default:
            let bits = wire.split(separator: "@", maxSplits: 1).last.flatMap { UInt64($0) } ?? 0
            return .offline(since: Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits)))
        }
    }

    private struct StepRequest: Encodable {
        var state: State
        var event: Event
    }

    private struct StepReply: Decodable {
        var state: State
        var effects: [Effect]
    }

    /// One `inbox.router_step`: the effects to publish, in order. A failed call is a bug
    /// (asserted in debug): nil, and `state` stays as it was.
    static func step(_ state: inout State, _ event: Event) -> [Effect]? {
        do {
            let reply: StepReply = try HomeRules.call("inbox.router_step", StepRequest(state: state, event: event))
            state = reply.state
            return reply.effects
        } catch {
            assertionFailure("\(error)")
            return nil
        }
    }

    private struct RouteRequest: Encodable {
        var state: State
        var intent: Intent
        var chief: String
    }

    /// `inbox.router_route`: where `submit` sends `intent`; a failed call is a bug and asks the owner.
    static func route(_ state: State, _ intent: Intent, chief: String) -> Route {
        do {
            return try HomeRules.call("inbox.router_route", RouteRequest(state: state, intent: intent, chief: chief))
        } catch {
            assertionFailure("\(error)")
            if case .other(let conversation?) = intent { return .byOwner(conversation) }
            return .local
        }
    }

    private struct MergedRequest: Encodable {
        var local: String
        var cloud: String?
    }

    /// `inbox.router_merged_connection`: online when either owner answers, else the local owner's.
    static func mergedConnection(local: HomeConnection, cloud: HomeConnection?) -> HomeConnection {
        do {
            let merged: String = try HomeRules.call("inbox.router_merged_connection",
                                                    MergedRequest(local: wire(local), cloud: cloud.map(wire)))
            return connection(merged)
        } catch {
            assertionFailure("\(error)")
            return local
        }
    }

    private struct RejectionRequest: Encodable {
        var owner: ConversationSummary.Owner
        var reason: String
    }

    /// `inbox.router_upload_rejection`: Cloud's "attachments unsupported" as the code the composer words.
    static func uploadRejection(owner: ConversationSummary.Owner, reason: String) -> String {
        do {
            return try HomeRules.call("inbox.router_upload_rejection", RejectionRequest(owner: owner, reason: reason))
        } catch {
            assertionFailure("\(error)")
            return reason
        }
    }
}
