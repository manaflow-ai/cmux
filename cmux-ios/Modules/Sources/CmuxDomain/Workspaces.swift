import Foundation

/// A workspace on one of the account's Macs: a named set of tabs (terminals, browsers, agent chats).
public struct Workspace: Identifiable, Sendable, Equatable, Codable {
    /// What the workspace's agents are doing, most urgent first.
    public enum Status: Sendable, Equatable, Codable {
        /// An agent asked something and waits for the person.
        case needsYou(agent: String, ask: String?)
        case working(agent: String, task: String?)
        /// An agent finished and the person has not looked yet.
        case finished(agent: String, summary: String?)
        case idle
    }

    public var id: String
    public var macID: Mac.ID
    public var macName: String
    public var name: String
    /// The group the workspace is filed under on the Mac, if any.
    public var group: String?
    public var status: Status
    public var lastActivity: Date?
    public var tabs: [WorkspaceTab]
    /// `#RRGGBB` when the person colored the workspace.
    public var colorHex: String?

    public init(
        id: String, macID: Mac.ID, macName: String, name: String, group: String? = nil,
        status: Status = .idle, lastActivity: Date? = nil, tabs: [WorkspaceTab] = [], colorHex: String? = nil
    ) {
        self.id = id
        self.macID = macID
        self.macName = macName
        self.name = name
        self.group = group
        self.status = status
        self.lastActivity = lastActivity
        self.tabs = tabs
        self.colorHex = colorHex
    }

    public var needsYou: Bool {
        if case .needsYou = status { true } else { false }
    }
}

public struct WorkspaceTab: Identifiable, Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable { case terminal, browser, agentChat }

    public var id: String
    public var kind: Kind
    public var title: String
    /// A terminal's working directory, an agent chat's agent, a browser page's host.
    public var subtitle: String?
    /// A browser tab's page. Nil for a new, empty tab and for the other kinds.
    public var url: URL?
    /// Pinned on the Mac: listed first, and never closed by a close of several tabs.
    public var isPinned: Bool
    /// The tab group the tab is in on the Mac, if any (`WorkspaceTabs.swift`).
    public var group: WorkspaceTabGroup?
    /// The name of an agent that is working, or waiting on an answer, in this tab's terminal.
    /// Closing the tab asks first.
    public var busyAgent: String?

    public init(
        id: String, kind: Kind, title: String, subtitle: String? = nil, url: URL? = nil,
        isPinned: Bool = false, group: WorkspaceTabGroup? = nil, busyAgent: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.url = url
        self.isPinned = isPinned
        self.group = group
        self.busyAgent = busyAgent
    }

    enum CodingKeys: String, CodingKey { case id, kind, title, subtitle, url, isPinned, group, busyAgent }

    /// A copy saved before a field existed still loads (a list keeps its rows on disk).
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            kind: try values.decode(Kind.self, forKey: .kind),
            title: try values.decode(String.self, forKey: .title),
            subtitle: try values.decodeIfPresent(String.self, forKey: .subtitle),
            url: try values.decodeIfPresent(URL.self, forKey: .url),
            isPinned: try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false,
            group: try values.decodeIfPresent(WorkspaceTabGroup.self, forKey: .group),
            busyAgent: try values.decodeIfPresent(String.self, forKey: .busyAgent)
        )
    }
}

/// Which workspaces a list shows.
public struct WorkspaceQuery: Sendable, Equatable {
    /// One Mac's workspaces, or every connected Mac's (nil).
    public var macID: Mac.ID?
    /// Matches the workspace's name. Empty: no filter.
    public var search: String

    public init(macID: Mac.ID? = nil, search: String = "") {
        self.macID = macID
        self.search = search
    }

    public static let all = WorkspaceQuery()
}

/// The workspaces of the account's Macs.
@MainActor
public protocol WorkspaceRepository: AnyObject {
    /// A paged, live list of the workspaces matching `query`, most recent activity first.
    func list(_ query: WorkspaceQuery) -> any WorkspaceList
    /// Creates a workspace on a Mac and returns it. Instant: no form.
    func create(on macID: Mac.ID) async throws(UserFacingError) -> Workspace
    func rename(_ id: Workspace.ID, to name: String) async throws(UserFacingError)
    func close(_ id: Workspace.ID) async throws(UserFacingError)
    /// How many workspaces wait on the person, for the tab's badge.
    func needsYouCount() -> AsyncStream<Int>
}

/// A paged, live list of workspaces. A name for the constrained port, not a protocol of its own:
/// a refining protocol cannot be handed on as `any PagedRepository<Workspace>` (the compiler fails
/// on that conversion), and every list goes through that one type.
public typealias WorkspaceList = PagedRepository<Workspace>
