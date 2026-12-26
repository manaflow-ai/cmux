public import Foundation

/// acpmux's answer to `_acpmux/pair_ticket_new`, as the app uses it. `ticket` is a secret: it goes into
/// the join line on the pasteboard and nowhere else (never the Settings page, a log or an error).
public nonisolated struct PairingTicketMade: Equatable, Sendable {
    public var ticket: String
    public var id: String
    /// The address the other computer opens. A `ws://` one is a loopback address there, which reaches
    /// this Mac only through a forwarded port.
    public var url: String
    public var expires: Date

    /// Nil when a field is missing, or when `ticket` has a character that a shell line cannot quote.
    public init?(_ answer: [String: Any]) {
        guard let ticket = answer["ticket"] as? String, let id = answer["id"] as? String, !id.isEmpty,
              let url = answer["url"] as? String, let expires = (answer["expires_at_unix"] as? NSNumber)?.doubleValue,
              !ticket.isEmpty, ticket.unicodeScalars.allSatisfy(Self.isPlain) else { return nil }
        self.ticket = ticket
        self.id = id
        self.url = url
        self.expires = Date(timeIntervalSince1970: expires)
    }

    /// The line for the other computer, as `cmux host ticket new` prints it: `printf` is a shell builtin,
    /// so no process has the ticket in its arguments.
    public var joinLine: String { "printf '%s\\n' '\(ticket)' | cmux host join" }

    /// The port to forward first, for a loopback `ws://` address; nil for `wss://`.
    public var forwardedPort: Int? {
        guard let parts = URLComponents(string: url), parts.scheme == "ws" else { return nil }
        return parts.port ?? 80
    }

    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "._-".unicodeScalars.contains(scalar))
    }
}

/// What lets another computer in here through pairing (`_acpmux/pair_list`): the tickets nobody used yet
/// and the credentials that used ones became. Phones are left out: Settings > Mobile has them.
public nonisolated struct PairingRecords: Equatable, Sendable {
    public nonisolated struct Ticket: Equatable, Sendable, Identifiable {
        public var id: String
        public var role: String
        public var label: String?
        public var expires: Date
    }

    public nonisolated struct Credential: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var role: String
        public var connected: Bool
    }

    public var tickets: [Ticket]
    public var credentials: [Credential]

    public init(tickets: [Ticket] = [], credentials: [Credential] = []) {
        self.tickets = tickets
        self.credentials = credentials
    }

    /// Nil when the answer is not a list. A row without an id cannot be revoked, so it is not shown.
    public init?(_ answer: [String: Any]) {
        guard let tickets = answer["tickets"] as? [[String: Any]], let devices = answer["devices"] as? [[String: Any]] else { return nil }
        self.tickets = tickets.compactMap { row in
            guard let id = row["id"] as? String, row["state"] as? String == "open", let expires = Self.date(row["expires_at"]) else { return nil }
            return Ticket(id: id, role: row["role"] as? String ?? "", label: row["label"] as? String, expires: expires)
        }
        credentials = devices.compactMap { row in
            guard let id = row["id"] as? String, !(row["revoked_at"] is String), let role = row["role"] as? String, role != "phone" else { return nil }
            return Credential(id: id, name: row["name"] as? String ?? id, role: role,
                              connected: ((row["connections"] as? NSNumber)?.intValue ?? 0) > 0)
        }
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}
