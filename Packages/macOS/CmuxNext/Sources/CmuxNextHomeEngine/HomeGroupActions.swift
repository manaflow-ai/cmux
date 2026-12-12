public import CmuxHomeCore
public import CmuxNextHomeModel
import Foundation

/// The one path for managing a person-to-person DM or group (plans/cmux-next/home-dm-group-chats):
/// the group info sheet, the Home row menu and the `home.*` group actions (palette, CLI, MCP) all
/// call it. Each op opens the conversation for its duration (`HomeStore.open`, paired with
/// `close`), so a Cloud conversation's subscription is live when the op goes out; one already
/// open stays open.
///
/// ```swift
/// let actions = HomeGroupActions(store: store, muting: sidebar, contacts: { home.contacts() })
/// let outcome = await actions.rename(id, to: "Lisbon trip")
/// ```
@MainActor
public struct HomeGroupActions: Sendable {
    private let store: HomeStore
    private let muting: any HomeConversationMuting
    private let contacts: @MainActor @Sendable () -> [HomeContact]

    /// - Parameters:
    ///   - store: The app's HomeStore (the single writer).
    ///   - muting: Where Hide Alerts goes (the app's ``HomeSidebarSource``).
    ///   - contacts: The people the user can add (team members and connections).
    public init(store: HomeStore, muting: any HomeConversationMuting, contacts: @escaping @MainActor @Sendable () -> [HomeContact]) {
        self.store = store
        self.muting = muting
        self.contacts = contacts
    }

    // MARK: Reading

    /// What the group info sheet shows for `id`; nil when the list has no such conversation.
    /// The rules (``HomeGroupActionsRules``) decide what it allows; Swift adds the words and muting.
    public func info(_ id: ConversationID) -> HomeGroupInfo? {
        guard let row = store.rows.first(where: { $0.id == id }) else { return nil }
        let me = store.me?.id
        let rules = HomeGroupActionsRules.info(row, me: me)
        var byID: [String: Participant] = [:]
        for participant in row.summary.participants where byID[participant.id.rawValue] == nil {
            byID[participant.id.rawValue] = participant
        }
        let members = rules.members.compactMap { byID[$0] }.map { HomeGroupMember($0, me: me) }
        let title = row.summary.title.isHomeInternalID ? "" : row.summary.title
        return HomeGroupInfo(conversation: id, isGroup: row.kind == .group, title: title, displayTitle: row.title,
                             members: members, canMute: muting.canMute(id), muted: muting.isMuted(id) || row.summary.muted,
                             memberCount: row.summary.memberCount,
                             chiefReplies: rules.showsChiefReplies ? (row.summary.chiefReplies ?? .default) : nil,
                             canAddPeople: rules.canAddPeople, canRename: rules.canRename)
    }

    /// The people the user can add to `id`: contacts not already in it.
    public func addable(to id: ConversationID) -> [HomeContact] {
        let row = store.rows.first { $0.id == id }
        let all = contacts()
        let indices = HomeGroupActionsRules.addable(all.map(HomeGroupActionsRules.Contact.init), present: row?.summary.participants.map(\.id) ?? [],
                                                    peopleOnly: row?.kind == .chief)
        return indices.filter { all.indices.contains($0) }.map { all[$0] }
    }

    /// The names in a comma-separated list (`--people "Aziz, leo@example.com"`), trimmed, without empties.
    public static func names(in list: String) -> [String] {
        HomeGroupActionsRules.names(in: list)
    }

    /// The member of `id` that `text` names: by id, else by name (any case).
    public func member(_ text: String, in id: ConversationID) -> ParticipantID? {
        HomeGroupActionsRules.member(text, in: store.rows.first { $0.id == id }?.summary.participants ?? [])
    }

    /// The contact `text` names: by id, else by name (any case), else a person or Chief of another
    /// conversation of mine with that name.
    public func contact(_ text: String) -> ParticipantID? {
        HomeGroupActionsRules.contact(text, contacts: contacts().map(HomeGroupActionsRules.Contact.init), participants: store.rows.flatMap(\.summary.participants),
                                      me: store.me?.id)
    }

    // MARK: Changes

    // The checks and outcomes are `compose.group.*` in Rust (``HomeGroupActionsRules``); these run the ops.

    /// Renames the group `id` (an empty title goes back to the members' names).
    public func rename(_ id: ConversationID, to title: String) async -> HomeGroupOutcome {
        await run(.rename, on: id) { _ in .renameConversation(conversation: id, title: title.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Adds `people` to the group `id`.
    public func add(_ people: [ParticipantID], to id: ConversationID, naming: String = "") async -> HomeGroupOutcome {
        await run(.add, on: id, naming: naming, people: people) { _ in .addParticipants(conversation: id, participants: people) }
    }

    /// Adds the people a comma-separated list names (contacts by name or id; an email of a cmux
    /// user the owner resolves). The first name nobody matches is refused before anything is sent.
    public func add(named list: String, to id: ConversationID) async -> HomeGroupOutcome {
        switch await namedPeople(list, purpose: "add", in: id) {
        case .people(let people, let naming): return await add(people.map(ParticipantID.init(rawValue:)), to: id, naming: naming)
        case .refused(let outcome): return outcome.groupOutcome
        case .lookup: return HomeComposeRules.Outcome.refused.groupOutcome
        }
    }

    /// Removes `person` from the group `id`; removing me is leaving (``leave(_:)``).
    public func remove(_ person: ParticipantID, from id: ConversationID) async -> HomeGroupOutcome {
        var request = book(id)
        request.text = person.rawValue
        let name = HomeGroupActionsRules.group("removalNaming", request, fallback: person.rawValue)
        return await run(.remove, on: id, naming: name, person: person) { _ in .removeParticipant(conversation: id, participant: person) }
    }

    /// Removes the member `text` names (id or name).
    public func remove(named text: String, from id: ConversationID) async -> HomeGroupOutcome {
        var request = book(id)
        request.text = text
        let found = HomeGroupActionsRules.group("removeNamed", request, fallback: HomeGroupActionsRules.RemoveNamed(person: nil, outcome: .refused))
        guard let person = found.person else { return (found.outcome ?? .refused).groupOutcome }
        return await remove(ParticipantID(rawValue: person), from: id)
    }

    /// I leave the group `id`; it goes from my list once the owner says so.
    public func leave(_ id: ConversationID) async -> HomeGroupOutcome {
        await run(.leave, on: id) { _ in .removeParticipant(conversation: id, participant: store.me?.id ?? ParticipantID(rawValue: "")) }
    }

    /// Starts a group of the people and Chiefs a comma-separated list names (`cmux chat create
    /// --members "Chief, Unii, aziz@manaflow.com"`), as New Message's first send does, then sets
    /// its Chiefs Reply setting when `replies` asks for one. The first name nobody matches is
    /// refused before anything is sent.
    public func create(named list: String, title: String, replies: ChiefReplyPolicy? = nil) async -> HomeGroupCreation {
        let people: [ParticipantID], naming: String
        switch await namedPeople(list, purpose: "create", in: nil) {
        case .people(let ids, let names): (people, naming) = (ids.map(ParticipantID.init(rawValue:)), names)
        case .refused(let outcome): return .refused(outcome.groupOutcome)
        case .lookup: return .refused(HomeComposeRules.Outcome.refused.groupOutcome)
        }
        let op = HomeOp.createGroup(title: title.trimmingCharacters(in: .whitespacesAndNewlines), participants: people)
        let id: ConversationID
        do {
            guard let made = try await store.perform(op).conversation else { return .refused(.refused("")) }
            id = made
        } catch let rejection as HomeRejection {
            return .refused(HomeGroupOutcome(rejection: rejection, naming: naming))
        } catch {
            return .refused(.refused(""))
        }
        let asks = HomeGroupActionsRules.Request(rows: [], replies: replies?.rawValue)
        if let replies, HomeGroupActionsRules.group("createSetsReplies", asks, fallback: replies != .default) {
            let outcome = await setChiefReplies(replies, id, waiting: true)
            guard outcome.succeeded else { return .refused(outcome) }
        }
        return .created(id)
    }

    /// Sets when the Chiefs of the group `id` answer (`cmux chat replies`, the group info's
    /// Chiefs Reply row). `waiting`: a group just made may not be listed yet; the op goes anyway.
    public func setChiefReplies(_ policy: ChiefReplyPolicy, _ id: ConversationID, waiting: Bool = false) async -> HomeGroupOutcome {
        await run(.setChiefReplies, on: id, waiting: waiting) { _ in .setChiefReplies(conversation: id, policy: policy) }
    }

    /// Hide Alerts (`on`) or Show Alerts for `id`.
    public func setMuted(_ on: Bool, _ id: ConversationID) -> HomeGroupOutcome {
        var request = book(id)
        request.canMute = muting.canMute(id)
        let outcome = HomeGroupActionsRules.group("muteGate", request, fallback: HomeComposeRules.Outcome.refused).groupOutcome
        if outcome == .done { muting.setMuted(on, id) }
        return outcome
    }

    /// Sends `text` to `id` as me. Offline, it waits for the owner (`queued`).
    public func send(_ text: String, to id: ConversationID) async -> HomeGroupOutcome {
        await run(.send, on: id, text: text) { .sendMessage(conversation: id, parts: [.text($0 ?? "")]) }
    }

    // MARK: Running one op

    /// The rows and me the rules look `id` up in.
    private func book(_ id: ConversationID?) -> HomeGroupActionsRules.Request {
        HomeGroupActionsRules.Request(rows: store.rows.map(HomeComposeRules.Row.init), me: store.me?.id.rawValue,
                                      conversation: id?.rawValue)
    }

    /// The people `list` names, asking the owner who each email is (`group.namedPeople`, one name at a time).
    private func namedPeople(_ list: String, purpose: String, in id: ConversationID?) async -> HomeGroupActionsRules.NamedStep {
        var request = book(id)
        request.contacts = contacts().map(HomeComposeRules.Contact.init)
        request.list = list
        request.purpose = purpose
        request.lookups = [:]
        // Each round looks up an email the list names and no earlier round did, so a list of n characters
        // takes at most n rounds; past that the rules are asking in a circle and the list is refused.
        for _ in 0...list.count {
            let step = HomeGroupActionsRules.group("namedPeople", request, fallback: HomeGroupActionsRules.NamedStep.refused(outcome: .refused))
            guard case .lookup(let email) = step else { return step }
            guard request.lookups?[email] == nil else { return .refused(outcome: .refused) }
            if case .member(let person)? = try? await store.resolve(.email(email)) {
                request.lookups?[email] = .some(person.id.rawValue)
            } else {
                request.lookups?[email] = .some(nil)
            }
        }
        return .refused(outcome: .refused)
    }

    /// Asks `group.gate` whether `change` may go, then opens `id` for the op (a Cloud op needs its
    /// subscription live), runs it, closes again, and settles the result (`group.settle`). `op` gets
    /// a send's trimmed text.
    private func run(_ change: HomeGroupActionsRules.Change, on id: ConversationID, naming: String = "", text: String? = nil,
                     person: ParticipantID? = nil, people: [ParticipantID]? = nil, waiting: Bool = false,
                     _ op: (String?) -> HomeOp) async -> HomeGroupOutcome {
        var request = book(id)
        request.change = change
        request.text = text
        request.person = person?.rawValue
        request.people = people?.map(\.rawValue)
        request.waiting = waiting
        let gate = HomeGroupActionsRules.group("gate", request, fallback: HomeGroupActionsRules.Gate.stop(outcome: .refused))
        let text: String?, leaves: Bool, unlisted: Bool
        switch gate {
        case .run(let typed, let leave, let notListed): (text, leaves, unlisted) = (typed, leave, notListed)
        case .stop(let outcome): return outcome.groupOutcome
        }
        if leaves { return await leave(id) }
        let op = op(text)
        let opens = !unlisted
        if opens { await store.open(id) }
        defer { if opens { store.close(id) } }
        let outcome: HomeComposeRules.Outcome
        do {
            _ = try await store.perform(op)
            outcome = .done
        } catch let rejection as HomeRejection {
            outcome = HomeComposeRules().outcome(rejection: rejection, naming: naming, removing: person != nil)
        } catch {
            outcome = .refused
        }
        return HomeGroupActionsRules.settle(change, outcome)
    }
}
