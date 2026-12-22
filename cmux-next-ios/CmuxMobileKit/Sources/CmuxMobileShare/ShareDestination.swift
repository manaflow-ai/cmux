import Foundation

/// Where the Share extension can send what was shared: Chief, an agent's chat, or a terminal on a Mac.
/// The app writes the list (``ShareSnapshot``) and the extension shows it; the extension has no link,
/// so the list is what the app last knew.
public struct ShareDestination: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case chief, agent, terminal
    }

    /// Stable across snapshots: `chief`, or `<kind>:<mac>:<workspace>:<tab>`. Recents keep it.
    public var id: String
    public var kind: Kind
    /// The chat's or terminal's title ("Chief" for Chief).
    public var title: String
    /// The workspace it is in (nil for Chief).
    public var workspaceTitle: String?
    public var macID: String?
    public var macName: String?
    public var workspaceID: String?
    public var tabID: String?
    /// The agent's harness for its mark (`claude`, `codex`, ...); nil for a terminal or Chief.
    public var harness: String?
    /// When the chat or terminal last had activity, for the order.
    public var activityAt: Date?
    /// Chief's avatar text (its monogram, as the app draws Chief: "C", initials or an emoji); nil
    /// for the others.
    public var avatar: String?
    /// Its workspace's icon (an SF Symbol name or an emoji) and place (branch, else folder name), as
    /// the Workspaces list draws the workspace's row.
    public var workspaceIcon: String?
    public var workspacePlace: String?

    public init(id: String, kind: Kind, title: String, workspaceTitle: String? = nil, macID: String? = nil,
                macName: String? = nil, workspaceID: String? = nil, tabID: String? = nil, harness: String? = nil,
                activityAt: Date? = nil, avatar: String? = nil, workspaceIcon: String? = nil, workspacePlace: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.workspaceTitle = workspaceTitle
        self.macID = macID
        self.macName = macName
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.harness = harness
        self.activityAt = activityAt
        self.avatar = avatar
        self.workspaceIcon = workspaceIcon
        self.workspacePlace = workspacePlace
    }

    /// Chief: one destination, whichever Chief the app has (its Mac's, else Cloud).
    public static func chief(macID: String? = nil, macName: String? = nil, avatar: String? = nil) -> ShareDestination {
        ShareDestination(id: chiefID, kind: .chief, title: "Chief", macID: macID, macName: macName, avatar: avatar)
    }

    public static let chiefID = "chief"

    /// A tab's destination id.
    public static func tabID(kind: Kind, macID: String, workspaceID: String, tabID: String) -> String {
        "\(kind.rawValue):\(macID):\(workspaceID):\(tabID)"
    }

    /// The line under the title: "workspace · Mac".
    public var detail: String {
        [workspaceTitle, macName].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }

    /// Whether `query` matches its title, workspace or Mac (case and diacritics ignored).
    public func matches(_ query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let haystack = [title, workspaceTitle ?? "", macName ?? "", harness ?? ""].joined(separator: " ")
        return words.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}
