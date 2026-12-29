import Foundation

/// One share as list shows it (never its secret or the room's tokens).
public nonisolated struct AgentSessionShare: Decodable, Sendable, Equatable, Identifiable {
    /// `provisioning`, `active`, `revoked`, `expired` or `closed`.
    public var state: String
    public var shareId: String
    public var session: String
    public var surface: UInt64
    public var createdAt: UInt64
    /// The creating request's `createId`, when its caller gave one.
    public var createId: String?
    public var expiresAt: UInt64
    public var expiresInSecs: UInt64
    public var usesLeft: UInt32
    /// The hosted room's origin, nil without one.
    public var room: String?
    /// The link invitees open (`<room>/i/<share_id>`, no secret in it); nil without a room, and from a
    /// daemon older than invite links.
    public var inviteUrl: String?
    public var guests: [AgentSessionShareGuest]
    /// The cmux accounts invited to the share; empty from a daemon older than invites.
    public var invitees: [AgentSessionShareInvitee]
    /// The link's role (`view` or `talk`); nil from a daemon older than link roles.
    public var role: String?
    /// The accounts asking for access, pending only; empty from a daemon older than requests.
    public var requests: [AgentSessionShareAccessRequest]

    public var id: String { shareId }
    public var isLive: Bool { state == "active" || state == "provisioning" }

    enum CodingKeys: String, CodingKey {
        case state, session, surface, room, guests, invitees, role, requests
        case shareId = "share_id"
        case createdAt = "created_at"
        case createId = "create_id"
        case expiresAt = "expires_at"
        case expiresInSecs = "expires_in_secs"
        case usesLeft = "uses_left"
        case inviteUrl = "invite_url"
    }

    public init(shareId: String, state: String, session: String, surface: UInt64, createdAt: UInt64 = 0, createId: String? = nil,
                expiresAt: UInt64 = 0, expiresInSecs: UInt64 = 0, usesLeft: UInt32 = 0, room: String? = nil, inviteUrl: String? = nil,
                guests: [AgentSessionShareGuest] = [], invitees: [AgentSessionShareInvitee] = [], role: String? = nil,
                requests: [AgentSessionShareAccessRequest] = []) {
        self.shareId = shareId
        self.state = state
        self.session = session
        self.surface = surface
        self.createdAt = createdAt
        self.createId = createId
        self.expiresAt = expiresAt
        self.expiresInSecs = expiresInSecs
        self.usesLeft = usesLeft
        self.room = room
        self.inviteUrl = inviteUrl
        self.guests = guests
        self.invitees = invitees
        self.role = role
        self.requests = requests
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decode(String.self, forKey: .state)
        shareId = try c.decode(String.self, forKey: .shareId)
        session = try c.decode(String.self, forKey: .session)
        surface = try c.decode(UInt64.self, forKey: .surface)
        createdAt = try c.decode(UInt64.self, forKey: .createdAt)
        createId = try c.decodeIfPresent(String.self, forKey: .createId)
        expiresAt = try c.decode(UInt64.self, forKey: .expiresAt)
        expiresInSecs = try c.decode(UInt64.self, forKey: .expiresInSecs)
        usesLeft = try c.decode(UInt32.self, forKey: .usesLeft)
        room = try c.decodeIfPresent(String.self, forKey: .room)
        inviteUrl = try c.decodeIfPresent(String.self, forKey: .inviteUrl)
        guests = try c.decode([AgentSessionShareGuest].self, forKey: .guests)
        invitees = try c.decodeIfPresent([AgentSessionShareInvitee].self, forKey: .invitees) ?? []
        role = try c.decodeIfPresent(String.self, forKey: .role)
        requests = try c.decodeIfPresent([AgentSessionShareAccessRequest].self, forKey: .requests) ?? []
    }
}

/// An account the owner invited to a share.
public nonisolated struct AgentSessionShareInvitee: Decodable, Sendable, Equatable, Identifiable {
    /// Trimmed and lowercased by the daemon: an email address or a cmux `@handle`.
    public var account: String
    /// `view`, `talk` or `drive`.
    public var role: String
    public var invitedAt: UInt64
    /// `invited` or `removed`.
    public var state: String

    public var id: String { account }
    public var isInvited: Bool { state == "invited" }

    enum CodingKeys: String, CodingKey {
        case account, role, state
        case invitedAt = "invited_at"
    }

    public init(account: String, role: String, invitedAt: UInt64, state: String) {
        self.account = account
        self.role = role
        self.invitedAt = invitedAt
        self.state = state
    }
}

public nonisolated struct AgentSessionShareGuest: Decodable, Sendable, Equatable, Identifiable {
    public var guestId: String
    /// The name the guest typed: a label, not proof.
    public var name: String
    public var joinedAt: UInt64
    /// `active`, `kicked` or `left`.
    public var state: String
    /// The invited account this guest joined as; nil for a link guest.
    public var account: String?
    /// The invited account's role (`view`, `talk` or `drive`); nil for a link guest.
    public var role: String?

    public var id: String { guestId }

    enum CodingKeys: String, CodingKey {
        case name, state, account, role
        case guestId = "guest_id"
        case joinedAt = "joined_at"
    }

    public init(guestId: String, name: String, joinedAt: UInt64, state: String, account: String? = nil, role: String? = nil) {
        self.guestId = guestId
        self.name = name
        self.joinedAt = joinedAt
        self.state = state
        self.account = account
        self.role = role
    }
}
