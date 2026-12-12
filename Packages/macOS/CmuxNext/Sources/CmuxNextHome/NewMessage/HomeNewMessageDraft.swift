public import CmuxHomeCore
public import CmuxNextHomeModel
public import Foundation

/// New Message as Messages has it (Lawrence 2026-10-19: no modal, a page):
/// the To: field's tokens and the text being typed into it, with the rules
/// for turning text into tokens, the suggestions under the field, and the
/// existing conversation the chosen people already have. A value type, so
/// the page and its tests share one source of truth.
///
/// ```swift
/// var draft = HomeNewMessageDraft()
/// draft.query = "ada"
/// draft.commit(contacts: contacts)          // "Ada" becomes a token
/// draft.existingConversation(in: rows, me: me) // her DM, when there is one
/// ```
public struct HomeNewMessageDraft: Hashable, Sendable {
    /// The To: field's tokens, in the order they were added.
    public private(set) var tokens: [HomeRecipientToken] = []
    /// The text typed after the last token (not a token yet).
    public var query = ""

    /// Creates an empty draft.
    public init() {}

    /// The recipients of the valid tokens, in order.
    public var recipients: [HomeRecipient] { tokens.compactMap(\.recipient) }
    /// Some token names nobody (it draws red; the send waits).
    public var hasInvalidTokens: Bool { tokens.contains { !$0.isValid } }
    /// Nothing chosen and nothing typed in the To: field.
    public var isEmpty: Bool { tokens.isEmpty && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// Several people: the first send makes a group.
    public var isGroup: Bool { recipients.count > 1 }

    /// Adds a chosen recipient as a token (once) and clears the typed text.
    public mutating func add(_ recipient: HomeRecipient) {
        _ = change("add", AddRequest(draft: wire, recipient: WireRecipient(recipient)))
    }

    /// Return, comma or Tab: the typed text becomes a token. It is the
    /// address it parses as, else the contact it names exactly (name or
    /// id), else the only contact whose name starts with it; otherwise an
    /// invalid (red) token. False when there was nothing to commit.
    @discardableResult
    public mutating func commit(contacts: [HomeContact]) -> Bool {
        change("commit", ContactsRequest(draft: wire, contacts: contacts.map(WireContact.init)))
    }

    /// Backspace with nothing typed removes the last token. False when the
    /// field had typed text (Backspace edits it) or no token.
    @discardableResult
    public mutating func deleteBackward() -> Bool {
        change("deleteBackward", DraftRequest(draft: wire))
    }

    /// Removes the token at `index` (its chip's delete).
    public mutating func remove(at index: Int) {
        guard tokens.indices.contains(index) else { return }
        _ = change("remove", RemoveRequest(draft: wire, index: index))
    }

    /// Characters that end a token as the person types them.
    public static let separators = CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)

    /// The recipient `text` names: an email address or phone number, else
    /// a contact by exact id or name, else the one contact whose name
    /// starts with it. Nil when it names nobody.
    public static func resolve(_ text: String, contacts: [HomeContact]) -> HomeRecipient? {
        let found: WireRecipient? = HomeComposeRules().call(
            "draft.resolve", ResolveRequest(text: text, contacts: contacts.map(WireContact.init)), fallback: nil)
        return found?.recipient
    }

    /// The suggestions under the To: field for the typed text: a typed
    /// address first, then people whose name has a word starting with the
    /// text, then names that contain it; people already chosen are left
    /// out. Empty text suggests nobody (Messages waits for a letter).
    public func suggestions(contacts: [HomeContact], limit: Int = 8) -> [HomeRecipient] {
        let found: [WireRecipient] = HomeComposeRules().call(
            "draft.suggestions", ContactsRequest(draft: wire, contacts: contacts.map(WireContact.init), limit: limit), fallback: [])
        return found.compactMap(\.recipient)
    }

    /// The Chiefs listed under the To: field before anything is typed
    /// (plans/cmux-next/chief-group-chats-DESIGN.md): the user's Chiefs not chosen yet, in the
    /// contacts' order, at most `limit`. Choosing one adds it as a token.
    public func chiefShortcuts(contacts: [HomeContact], limit: Int = 6) -> [HomeContact] {
        let found: [WireContact] = HomeComposeRules().call(
            "draft.chiefShortcuts", ContactsRequest(draft: wire, contacts: contacts.map(WireContact.init), limit: limit), fallback: [])
        return found.compactMap(\.contact)
    }

    /// The people listed under the To: field before anything is typed: the Chiefs
    /// (``chiefShortcuts(contacts:limit:)``), then every team member not chosen yet, in the
    /// contacts' order (the user, 2026-10-21: everyone on the team is someone to chat to).
    ///
    /// - Parameters:
    ///   - contacts: Everyone New Message offers (``HomeContact/merged(team:connections:agents:)``).
    ///   - chiefLimit: At most this many Chiefs lead the list.
    /// - Returns: The Chiefs, then the team members, none already a token.
    public func idleSuggestions(contacts: [HomeContact], chiefLimit: Int = 6) -> [HomeContact] {
        let found: [WireContact] = HomeComposeRules().call(
            "draft.idleSuggestions", ContactsRequest(draft: wire, contacts: contacts.map(WireContact.init), limit: chiefLimit), fallback: [])
        return found.compactMap(\.contact)
    }

    /// The conversation that already has exactly the chosen people (one
    /// person: their DM or the Chief's conversation; several: a group with
    /// exactly them), newest first as the inbox lists it. Nil while a
    /// token is invalid or nobody is chosen. An address matches a person
    /// invited by that address.
    public func existingConversation(in rows: [InboxRow], me: ParticipantID?) -> ConversationID? {
        let request = ExistingRequest(draft: wire, rows: rows.map(HomeComposeRules.Row.init), me: me?.rawValue)
        let id: String? = HomeComposeRules().call("draft.existingConversation", request, fallback: nil)
        return id.map(ConversationID.init(rawValue:))
    }

    /// Why the first send cannot go yet (shown under the To: field), or nil
    /// when it can: a red token first, then nobody chosen.
    public var sendBlocker: String? {
        if let invalid = tokens.first(where: { !$0.isValid }) { return HomeConversationStrings.unknownRecipient(invalid.text) }
        return recipients.isEmpty ? Self.needsRecipientNotice : nil
    }

    /// "Add someone in To: first."
    public static var needsRecipientNotice: String { HomeConversationStrings.needsRecipient }

    /// The title of the list's draft row (Messages keeps "New Message" until the first send).
    public static var rowTitle: String { HomeConversationStrings.composeTitle }

    // MARK: Rust

    // The To: field's rules are `compose.draft.*` in Rust (cmux-home-rules); the draft goes over as
    // its JSON (`compose::types::Draft`) and the reply is the draft after the change.

    private var wire: WireDraft { WireDraft(tokens: tokens.map(WireToken.init), query: query) }

    @discardableResult
    private mutating func change(_ name: String, _ request: some Encodable) -> Bool {
        let reply: Changed = HomeComposeRules().call("draft.\(name)", request, fallback: Changed(draft: wire, changed: false))
        tokens = reply.draft.tokens.map(\.token)
        query = reply.draft.query
        return reply.changed
    }
}

private struct WireContact: Codable {
    var id: String
    var name: String
    var source: String

    init(_ contact: HomeContact) {
        id = contact.id.rawValue
        name = contact.name
        source = switch contact.source {
        case .team: "team"
        case .connection: "connection"
        case .agent: "agent"
        }
    }

    var contact: HomeContact? {
        let kind: HomeContact.Source
        switch source {
        case "team": kind = .team
        case "connection": kind = .connection
        case "agent": kind = .agent
        default: return nil
        }
        return HomeContact(id: ParticipantID(rawValue: id), name: name, source: kind)
    }
}

private struct WireAddress: Codable {
    var kind: String
    var value: String
}

private struct WireRecipient: Codable {
    var kind: String
    var contact: WireContact?
    var address: WireAddress?

    init(_ recipient: HomeRecipient) {
        switch recipient {
        case .contact(let contact):
            kind = "contact"
            self.contact = WireContact(contact)
        case .address(let address):
            kind = "address"
            self.address = switch address {
            case .email(let value): WireAddress(kind: "email", value: value)
            case .phone(let value): WireAddress(kind: "phone", value: value)
            }
        }
    }

    var recipient: HomeRecipient? {
        switch (kind, contact, address) {
        case ("contact", let contact?, _): contact.contact.map(HomeRecipient.contact)
        case ("address", _, let address?) where address.kind == "email": HomeRecipient.address(.email(address.value))
        case ("address", _, let address?) where address.kind == "phone": HomeRecipient.address(.phone(address.value))
        default: nil
        }
    }
}

private struct WireToken: Codable {
    var text: String
    var recipient: WireRecipient?

    init(_ token: HomeRecipientToken) {
        text = token.text
        recipient = token.recipient.map(WireRecipient.init)
    }

    var token: HomeRecipientToken {
        HomeRecipientToken(text: text, recipient: recipient?.recipient)
    }
}

private struct WireDraft: Codable {
    var tokens: [WireToken]
    var query: String
}

private struct Changed: Decodable {
    var draft: WireDraft
    var changed: Bool
}

private struct DraftRequest: Encodable {
    var draft: WireDraft
}

private struct AddRequest: Encodable {
    var draft: WireDraft
    var recipient: WireRecipient
}

private struct RemoveRequest: Encodable {
    var draft: WireDraft
    var index: Int
}

private struct ContactsRequest: Encodable {
    var draft: WireDraft
    var contacts: [WireContact]
    var limit: Int?
}

private struct ResolveRequest: Encodable {
    var text: String
    var contacts: [WireContact]
}

private struct ExistingRequest: Encodable {
    var draft: WireDraft
    var rows: [HomeComposeRules.Row]
    var me: String?
}
