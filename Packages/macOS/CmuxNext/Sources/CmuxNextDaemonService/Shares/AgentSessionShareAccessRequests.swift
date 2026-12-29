public import CmuxNextDaemon
import Foundation

/// `agent-session-share-request-approve`: the account's pending access request on the share goes, and
/// the account is invited as `role` (`view`, the daemon's default, unless the owner picks `talk`).
/// `share.unknown` when the account has no pending request there.
public nonisolated struct AgentSessionShareRequestApproveRequest: DaemonRequest {
    public typealias Response = JSONValue
    public static let command = "agent-session-share-request-approve"

    public var shareId: String
    public var account: String
    public var role: String?

    public init(shareId: String, account: String, role: String? = nil) {
        self.shareId = shareId
        self.account = account
        self.role = role
    }
}

/// `agent-session-share-request-decline`: the account's request on the share is declined; it is not
/// told and cannot ask again.
public nonisolated struct AgentSessionShareRequestDeclineRequest: DaemonRequest {
    public typealias Response = JSONValue
    public static let command = "agent-session-share-request-decline"

    public var shareId: String
    public var account: String

    public init(shareId: String, account: String) {
        self.shareId = shareId
        self.account = account
    }
}

/// A signed-in account that opened the share's link without access and asked in. `account` and
/// `avatarUrl` are the room's attestation of its sign-in; `name` is its account's display name.
public nonisolated struct AgentSessionShareAccessRequest: Decodable, Sendable, Equatable, Identifiable {
    public var account: String
    public var name: String
    public var avatarUrl: String?
    public var requestedAt: UInt64
    /// `pending` (list shows no declined one).
    public var state: String

    public var id: String { account }

    enum CodingKeys: String, CodingKey {
        case account, name, state
        case avatarUrl = "avatar_url"
        case requestedAt = "requested_at"
    }

    public init(account: String, name: String, avatarUrl: String? = nil, requestedAt: UInt64, state: String = "pending") {
        self.account = account
        self.name = name
        self.avatarUrl = avatarUrl
        self.requestedAt = requestedAt
        self.state = state
    }
}
