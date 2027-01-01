public import CmuxNextDaemon
import Foundation

/// `agent-session-share-invite`: the cmux account `account` (an email or `@handle`) may join the share
/// after signing in, as `role` (`view` watches, `talk` sends held messages, `drive` sends and cancels
/// without owner approval; the daemon's default is `talk`). Drive is for this named account only.
/// The same role again changes nothing; another role changes the invite's role in place.
public nonisolated struct AgentSessionShareInviteRequest: DaemonRequest {
    public typealias Response = JSONValue
    public static let command = "agent-session-share-invite"

    public var shareId: String
    public var account: String
    public var role: String?

    public init(shareId: String, account: String, role: String? = nil) {
        self.shareId = shareId
        self.account = account
        self.role = role
    }
}

/// `agent-session-share-invite-chat`: `account` is invited to the chat on `surface` as `role`, on the chat's
/// invite share, which the daemon makes in the same step when the chat has none (lasting `ttlSecs`, 7 days
/// by default). A refusal leaves no share. `ownerToken` is spent only when that share opens in a hosted
/// room; without one there the daemon answers `share.needs_sign_in`. The answer is the invite's (`share_id`,
/// `account`, `role`, `state`, `invite_url`) with `created_share` and `expires_at`.
public nonisolated struct AgentSessionShareInviteChatRequest: DaemonRequest {
    public typealias Response = JSONValue
    public static let command = "agent-session-share-invite-chat"

    public var surface: UInt64
    /// The acpmux session the caller saw on `surface` (`share.chat_moved` when it shows another by now).
    public var session: String?
    public var account: String
    public var role: String?
    public var ttlSecs: UInt64?
    /// The caller's id for a share this makes (list shows it).
    public var createId: String?
    public var ownerToken: String?

    public init(surface: UInt64, session: String? = nil, account: String, role: String? = nil, ttlSecs: UInt64? = nil,
                createId: String? = nil, ownerToken: String? = nil) {
        self.surface = surface
        self.session = session
        self.account = account
        self.role = role
        self.ttlSecs = ttlSecs
        self.createId = createId
        self.ownerToken = ownerToken
    }
}
