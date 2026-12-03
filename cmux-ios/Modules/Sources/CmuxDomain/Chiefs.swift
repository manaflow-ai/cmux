import Foundation

/// A Chief: a long-lived conversation with the agent that runs the person's work, in Cloud or on
/// one of their Macs.
public struct Chief: Identifiable, Sendable, Equatable, Codable {
    public enum Home: Sendable, Equatable, Codable {
        case cloud
        case mac(id: Mac.ID, name: String)
    }

    public var id: String
    public var name: String
    public var home: Home
    /// The last message's text, already reduced to a preview. Nil: no message yet.
    public var preview: String?
    public var lastActivity: Date?
    public var unreadCount: Int
    /// The Chief asked something and waits for the person.
    public var needsYou: Bool
    public var isTyping: Bool
    public var isMuted: Bool

    public init(
        id: String, name: String, home: Home, preview: String? = nil, lastActivity: Date? = nil,
        unreadCount: Int = 0, needsYou: Bool = false, isTyping: Bool = false, isMuted: Bool = false
    ) {
        self.id = id
        self.name = name
        self.home = home
        self.preview = preview
        self.lastActivity = lastActivity
        self.unreadCount = unreadCount
        self.needsYou = needsYou
        self.isTyping = isTyping
        self.isMuted = isMuted
    }

    public var isUnread: Bool { unreadCount > 0 }
}

/// The account's Chiefs, newest activity first.
@MainActor
public protocol ChiefRepository: PagedRepository where Item == Chief {
    /// Starts a new Chief and returns it. Instant: no form.
    func create() async throws(UserFacingError) -> Chief
    func rename(_ id: Chief.ID, to name: String) async throws(UserFacingError)
    func delete(_ id: Chief.ID) async throws(UserFacingError)
    func setMuted(_ muted: Bool, for id: Chief.ID) async throws(UserFacingError)
    func markRead(_ id: Chief.ID) async
}
