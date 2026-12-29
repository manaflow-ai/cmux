public import CmuxNextDaemon
import Foundation

/// `agent-session-share-create`: a new link for the chat on `surface`. `ownerToken` is the owner's
/// cmux install token, which the daemon spends once on the hosted room's provisioning and never
/// stores; without one a daemon bridged to a room answers `share.needs_sign_in`.
public nonisolated struct AgentSessionShareCreateRequest: DaemonRequest {
    public typealias Response = AgentSessionShareCreated
    public static let command = "agent-session-share-create"

    public var surface: UInt64
    /// The acpmux session the caller saw on `surface`; the daemon refuses (`share.chat_moved`) when
    /// the surface shows another one by the time the request arrives.
    public var session: String?
    /// The caller's id for this request: list shows it, so a caller whose create went unanswered
    /// can find and end that one share.
    public var createId: String?
    public var ttlSecs: UInt64?
    public var uses: UInt32?
    public var ownerToken: String?
    /// What the link's guests may do (`view` or `talk`); nil leaves the daemon's default and is left
    /// out of the frame, since a daemon older than link roles refuses an unknown field.
    public var role: String?
    /// What a guest signed in to cmux may do on the link (`view` or `talk`; the daemon's default is
    /// `talk`); nil is left out of the frame, like `role`.
    public var signedInRole: String?

    public init(surface: UInt64, session: String? = nil, createId: String? = nil, ttlSecs: UInt64? = nil, uses: UInt32? = nil,
                ownerToken: String? = nil, role: String? = nil, signedInRole: String? = nil) {
        self.surface = surface
        self.session = session
        self.createId = createId
        self.ttlSecs = ttlSecs
        self.uses = uses
        self.ownerToken = ownerToken
        self.role = role
        self.signedInRole = signedInRole
    }
}

/// `agent-session-share-list`: every share, or the shares of the chat on `surface`.
public nonisolated struct AgentSessionShareListRequest: DaemonRequest {
    public typealias Response = AgentSessionShareList
    public static let command = "agent-session-share-list"

    public var surface: UInt64?

    public init(surface: UInt64? = nil) { self.surface = surface }
}

/// `agent-session-share-room`: the room new links go to and the cmux API whose install token it takes
/// (cmux-tui `platform::share_owner_api`). The owner token for a create comes from that API, so a room
/// never gets another environment's token (cmux#31372).
public nonisolated struct AgentSessionShareRoomRequest: DaemonRequest {
    public typealias Response = AgentSessionShareRoom
    public static let command = "agent-session-share-room"

    public init() {}
}
