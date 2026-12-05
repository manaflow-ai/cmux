import CmuxHomeCore
import CmuxNextHomeModel
import Foundation

/// The Swift caller of the Rust `inbox.group_actions_*` rules
/// (cmux-tui/crates/cmux-home-rules/src/inbox/actions.rs): what the group info sheet allows,
/// whom the user can add, and which person or Chief a typed name means. ``HomeGroupActions``
/// keeps the store, the ops it sends and the words; the rules decide. A failed op takes a safe
/// default (nothing allowed, nobody matched) after an assertion in debug builds.
nonisolated enum HomeGroupActionsRules {
    /// What `inbox.group_actions_info` decides for one row.
    struct Info: Decodable, Equatable {
        /// The members' ids, me first, the rest in order.
        var members: [String]
        var showsChiefReplies: Bool
        var canAddPeople: Bool
        var canRename: Bool
        var isMyCloudChief: Bool

        static let none = Info(members: [], showsChiefReplies: false, canAddPeople: false, canRename: false, isMyCloudChief: false)
    }

    /// A contact as the rules read it (`HomeContact`, its source's case name).
    struct Contact: Encodable {
        var id: String
        var name: String
        var source: String

        /// `HomeContact` is the main actor's, so its caller turns it into this one there.
        @MainActor init(_ contact: HomeContact) {
            id = contact.id.rawValue
            name = contact.name
            switch contact.source {
            case .team: source = "team"
            case .connection: source = "connection"
            case .agent: source = "agent"
            }
        }
    }

    private struct InfoFacts: Encodable {
        var isGroup: Bool
        var declaredChief: Bool
        var ownerCloud: Bool
        var myChiefLine: Bool
        var me: String?
        var participants: [Participant]
    }

    private struct AddableRequest: Encodable {
        var contacts: [Contact]
        var present: [String]
        var peopleOnly: Bool
    }

    private struct NamesRequest: Encodable {
        var list: String
    }

    private struct NamedRequest: Encodable {
        var text: String
        var contacts: [Contact]
        var participants: [Participant]
        var me: String?
    }

    /// `HomeGroupActions.info`'s decisions for `row`.
    static func info(_ row: InboxRow, me: ParticipantID?) -> Info {
        let facts = InfoFacts(isGroup: row.kind == .group, declaredChief: row.summary.declaredKind == .chief,
                              ownerCloud: row.summary.owner == .cloud,
                              myChiefLine: me.map { row.summary.isMyChiefLine(me: $0) } ?? false,
                              me: me?.rawValue, participants: row.summary.participants)
        do {
            return try HomeRules.call("inbox.group_actions_info", facts)
        } catch {
            assertionFailure("\(error)")
            return .none
        }
    }

    /// The indices of `contacts` the user can add to a conversation whose members are `present`.
    static func addable(_ contacts: [Contact], present: [ParticipantID], peopleOnly: Bool) -> [Int] {
        let request = AddableRequest(contacts: contacts, present: present.map(\.rawValue), peopleOnly: peopleOnly)
        do {
            return try HomeRules.call("inbox.group_actions_addable", request)
        } catch {
            assertionFailure("\(error)")
            return []
        }
    }

    /// The names in a comma-separated list, trimmed, without empties.
    static func names(in list: String) -> [String] {
        do {
            return try HomeRules.call("inbox.group_actions_names", NamesRequest(list: list))
        } catch {
            assertionFailure("\(error)")
            return []
        }
    }

    /// The member of `participants` that `text` names: by id, else by name (any case).
    static func member(_ text: String, in participants: [Participant]) -> ParticipantID? {
        namedRule("inbox.group_actions_member", NamedRequest(text: text, contacts: [], participants: participants, me: nil))
    }

    /// The contact `text` names, else an active person or Chief (not me) of `participants`.
    static func contact(_ text: String, contacts: [Contact], participants: [Participant], me: ParticipantID?) -> ParticipantID? {
        namedRule("inbox.group_actions_contact",
              NamedRequest(text: text, contacts: contacts, participants: participants, me: me?.rawValue))
    }

    private static func namedRule(_ op: String, _ request: NamedRequest) -> ParticipantID? {
        do {
            let id: String? = try HomeRules.call(op, request)
            return id.map(ParticipantID.init(rawValue:))
        } catch {
            assertionFailure("\(error)")
            return nil
        }
    }
}

/// The `compose.group.*` ops (cmux-tui/crates/cmux-home-rules/src/compose/group.rs) that decide
/// ``HomeGroupActions``' changes: the checks before an op, the people a list names, and what an
/// op's result comes to. Swift runs the ops and words the outcome.
extension HomeGroupActionsRules {
    /// A `compose.group.*` request: the book (rows, me, contacts) and what the op reads.
    nonisolated struct Request: Encodable {
        var rows: [HomeComposeRules.Row]
        var me: String?
        var contacts: [HomeComposeRules.Contact]?
        var conversation: String?
        var change: String?
        var text: String?
        var person: String?
        var people: [String]?
        var waiting: Bool?
        var canMute: Bool?
        var list: String?
        var purpose: String?
        var lookups: [String: String?]?
        var replies: String?
    }

    /// `group.gate`: run (a send's trimmed text; a removal of me is a leave; an unlisted new group
    /// goes unopened), or stop with an outcome.
    nonisolated struct Gate: Decodable {
        var kind: String
        var text: String?
        var leave: Bool?
        var unlisted: Bool?
        var outcome: HomeComposeRules.Outcome?

        static let refused = Gate(kind: "stop", outcome: .refused)
    }

    /// `group.namedPeople`: look up an email, run with these people, or stop.
    nonisolated struct NamedStep: Decodable {
        var kind: String
        var email: String?
        var people: [String]?
        var naming: String?
        var outcome: HomeComposeRules.Outcome?

        static let refused = NamedStep(kind: "refused", outcome: .refused)
    }

    /// `group.removeNamed`: the member's id, or the outcome that stops it.
    nonisolated struct RemoveNamed: Decodable {
        var person: String?
        var outcome: HomeComposeRules.Outcome?
    }

    private nonisolated struct Settle: Encodable {
        var change: String
        var outcome: HomeComposeRules.Outcome
    }

    /// Runs `compose.group.NAME` on `request`, with `fallback` on a failure (see ``HomeComposeRules/call(_:_:fallback:)``).
    nonisolated static func group<Out: Decodable>(_ name: String, _ request: Request, fallback: @autoclosure () -> Out) -> Out {
        HomeComposeRules().call("group.\(name)", request, fallback: fallback())
    }

    /// `group.settle`: a send offline is queued, a leave done is left; the rest as they came.
    nonisolated static func settle(_ change: String, _ outcome: HomeComposeRules.Outcome) -> HomeGroupOutcome {
        HomeComposeRules().call("group.settle", Settle(change: change, outcome: outcome), fallback: outcome).groupOutcome
    }
}
