import Foundation

public nonisolated struct AgentSessionShareRoom: Decodable, Sendable, Equatable {
    /// The room's origin; nil when the daemon has none (its links have no URL).
    public var room: String?
    /// The API the owner token must come from; nil for a room the daemon does not know.
    public var ownerApi: String?

    enum CodingKeys: String, CodingKey {
        case room
        case ownerApi = "owner_api"
    }

    public init(room: String?, ownerApi: String?) {
        self.room = room
        self.ownerApi = ownerApi
    }
}

/// What create answers. `url` is the guest link (`<room>/g/<share_id>#<secret>`), nil when the
/// daemon has no hosted room; the secret travels only inside it and is not kept here.
public nonisolated struct AgentSessionShareCreated: Decodable, Sendable, Equatable {
    public var shareId: String
    public var url: String?
    /// Milliseconds since 1970.
    public var expiresAt: UInt64
    public var session: String
    public var surface: UInt64
    public var usesLeft: UInt32

    enum CodingKeys: String, CodingKey {
        case url, session, surface
        case shareId = "share_id"
        case expiresAt = "expires_at"
        case usesLeft = "uses_left"
    }

    public init(shareId: String, url: String?, expiresAt: UInt64, session: String, surface: UInt64, usesLeft: UInt32) {
        self.shareId = shareId
        self.url = url
        self.expiresAt = expiresAt
        self.session = session
        self.surface = surface
        self.usesLeft = usesLeft
    }
}

public nonisolated struct AgentSessionShareList: Decodable, Sendable, Equatable {
    public var shares: [AgentSessionShare]

    public init(shares: [AgentSessionShare]) { self.shares = shares }
}
