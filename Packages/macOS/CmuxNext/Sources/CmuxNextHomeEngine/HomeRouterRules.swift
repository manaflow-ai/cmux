public import CmuxHomeCore
import Foundation
internal import CmuxNextHomeModel

/// `HomeSourceRouter`'s bookkeeping on the wire of Rust's `inbox.router_*` ops (cmux-home-rules
/// `inbox/router.rs`): which owner each conversation routes to, the merged connection and the
/// inbox revisions. Swift keeps the payloads; an event names ids, an effect names what to publish.
nonisolated enum HomeRouterRules {
    // `State`, `Summary`, `Event`, `Effect`, `Intent` and `Route` are generated from `router.rs`
    // (cmux-tui/bindings/codegen/swift_ffi/home_rules.json); Swift adds the two inits below.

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

extension HomeRouterRules.Summary {
    nonisolated init(_ summary: ConversationSummary) {
        self.init(id: summary.id.rawValue, participants: summary.participants.map(\.id.rawValue))
    }
}

extension HomeRouterRules.Intent {
    /// A `HomeOp` as `submit` routes it; Rust reads only whether a group has invites (a local channel has none).
    nonisolated init(_ op: HomeOp) {
        switch op {
        case .createGroup(_, let ids, let invites):
            self = .createGroup(ids: ids.map(\.rawValue), invites: Array(repeating: "invite", count: invites.count))
        case .startConversation: self = .startConversation
        case .invite: self = .invite
        case .openDirect: self = .openDirect
        case .createChief: self = .createChief
        default: self = .other(conversation: op.conversation?.rawValue)
        }
    }
}
