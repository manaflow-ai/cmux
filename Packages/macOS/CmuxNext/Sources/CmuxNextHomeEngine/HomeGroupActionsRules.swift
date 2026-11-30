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
        named("inbox.group_actions_member", NamedRequest(text: text, contacts: [], participants: participants, me: nil))
    }

    /// The contact `text` names, else an active person or Chief (not me) of `participants`.
    static func contact(_ text: String, contacts: [Contact], participants: [Participant], me: ParticipantID?) -> ParticipantID? {
        named("inbox.group_actions_contact",
              NamedRequest(text: text, contacts: contacts, participants: participants, me: me?.rawValue))
    }

    private static func named(_ op: String, _ request: NamedRequest) -> ParticipantID? {
        do {
            let id: String? = try HomeRules.call(op, request)
            return id.map(ParticipantID.init(rawValue:))
        } catch {
            assertionFailure("\(error)")
            return nil
        }
    }
}
