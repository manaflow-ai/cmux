public import CmuxNextDaemon
import Foundation

/// `agent-session-share-revoke`: the link stops working and its guests leave.
public nonisolated struct AgentSessionShareRevokeRequest: DaemonRequest {
    public typealias Response = JSONValue
    public static let command = "agent-session-share-revoke"

    public var shareId: String

    public init(shareId: String) { self.shareId = shareId }
}

/// `agent-session-share-kick`: one guest leaves the link and cannot join again.
public nonisolated struct AgentSessionShareKickRequest: DaemonRequest {
    public typealias Response = JSONValue
    public static let command = "agent-session-share-kick"

    public var shareId: String
    public var guestId: String

    public init(shareId: String, guestId: String) {
        self.shareId = shareId
        self.guestId = guestId
    }
}

/// `agent-session-share-uninvite`: the account joins no more, and every guest it joined as leaves.
public nonisolated struct AgentSessionShareUninviteRequest: DaemonRequest {
    public typealias Response = JSONValue
    public static let command = "agent-session-share-uninvite"

    public var shareId: String
    public var account: String

    public init(shareId: String, account: String) {
        self.shareId = shareId
        self.account = account
    }
}
