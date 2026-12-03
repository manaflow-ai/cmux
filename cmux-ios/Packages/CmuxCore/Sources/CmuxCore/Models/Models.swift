import Foundation

/// The signed-in person.
public struct Account: Sendable, Hashable, Identifiable {
    public let id: String
    public var name: String
    public var email: String

    public init(id: String, name: String, email: String) {
        self.id = id
        self.name = name
        self.email = email
    }

    /// Up to two initials for the account avatar.
    public var initials: String {
        let words = name.split(separator: " ").prefix(2)
        let letters = words.compactMap(\.first).map(String.init).joined().uppercased()
        return letters.isEmpty ? String(email.prefix(1)).uppercased() : letters
    }
}

/// A space the person's Macs are signed in to: Personal, or a team.
public struct Team: Sendable, Hashable, Identifiable {
    public let id: String
    public var name: String
    /// The stored `#RRGGBB` (the dark value of a team color).
    public var colorHex: String
    /// nil draws the name's first letter.
    public var glyph: String?
    public var isPersonal: Bool

    public init(id: String, name: String, colorHex: String, glyph: String? = nil, isPersonal: Bool = false) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.glyph = glyph
        self.isPersonal = isPersonal
    }
}

/// A Mac the phone can reach.
public struct Mac: Sendable, Hashable, Identifiable {
    public let id: String
    public var name: String
    public var teamID: Team.ID
    public var isOnline: Bool

    public init(id: String, name: String, teamID: Team.ID, isOnline: Bool) {
        self.id = id
        self.name = name
        self.teamID = teamID
        self.isOnline = isOnline
    }
}

/// What an agent or a workspace is doing, as the lists show it.
public enum Activity: String, Sendable, Hashable, CaseIterable {
    case idle, working, needsYou, finished, failed
}

/// A workspace on a Mac: a set of terminal, agent and browser tabs.
public struct Workspace: Sendable, Hashable, Identifiable {
    public let id: String
    public var title: String
    public var macID: Mac.ID
    /// The folder or branch line under the title.
    public var detail: String
    public var activity: Activity
    public var tabCount: Int
    public var isUnread: Bool
    public var updatedAt: Date

    public init(id: String, title: String, macID: Mac.ID, detail: String, activity: Activity, tabCount: Int, isUnread: Bool, updatedAt: Date) {
        self.id = id
        self.title = title
        self.macID = macID
        self.detail = detail
        self.activity = activity
        self.tabCount = tabCount
        self.isUnread = isUnread
        self.updatedAt = updatedAt
    }
}

/// A conversation on Home.
public struct Conversation: Sendable, Hashable, Identifiable {
    /// Who the conversation is with.
    public enum Kind: String, Sendable, Hashable {
        case chief, agent
    }

    public let id: String
    public var title: String
    public var preview: String
    public var kind: Kind
    public var isPinned: Bool
    public var isUnread: Bool
    public var updatedAt: Date

    public init(id: String, title: String, preview: String, kind: Kind, isPinned: Bool, isUnread: Bool, updatedAt: Date) {
        self.id = id
        self.title = title
        self.preview = preview
        self.kind = kind
        self.isPinned = isPinned
        self.isUnread = isUnread
        self.updatedAt = updatedAt
    }
}

/// One entry of the Feed: something an agent did or needs.
public struct FeedItem: Sendable, Hashable, Identifiable {
    /// Why the entry is in the Feed.
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case needsYou, finished, failed
    }

    public let id: String
    public var title: String
    public var detail: String
    public var workspaceTitle: String
    public var kind: Kind
    public var isRead: Bool
    public var date: Date

    public init(id: String, title: String, detail: String, workspaceTitle: String, kind: Kind, isRead: Bool, date: Date) {
        self.id = id
        self.title = title
        self.detail = detail
        self.workspaceTitle = workspaceTitle
        self.kind = kind
        self.isRead = isRead
        self.date = date
    }
}
