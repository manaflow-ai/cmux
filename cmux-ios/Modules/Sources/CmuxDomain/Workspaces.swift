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
    /// One of the Mac's nine workspace colors by name (``WorkspaceGroup/colors``) when the person
    /// picked one from the menu. Wins over `colorHex`.
    public var colorName: String?
    /// Pinned on the Mac: listed under Pinned.
    public var isPinned: Bool
    /// Marked unread on the Mac.
    public var isUnread: Bool
    /// What a `.needsYou` agent waits for, when the Mac knows. Nil: it is just waiting.
    public var waiting: Waiting?
    /// The git branch of the workspace's folder, if it has one.
    public var branch: String?
    /// The workspace's folder on the Mac (`~/code/app`).
    public var directory: String?
    /// The icon the person set: an SF Symbol name or one emoji.
    public var icon: String?
    /// The Mac is still making the workspace (the row shows before the Mac answers).
    public var isCreating: Bool
    /// The group of `group`, with what its header draws (`WorkspaceEdits.swift`).
    public var groupDetail: WorkspaceGroup?
    /// What this phone may do to the workspace. A menu lists only these.
    public var actions: WorkspaceActions
    /// The id the Mac's links and CLI use (`ws_…`), for the Copy menu. Nil: nothing to copy.
    public var publicID: String?

    /// What an agent that needs the person waits for.
    public enum Waiting: String, Sendable, Equatable, Codable { case permission, question }

    public init(
        id: String, macID: Mac.ID, macName: String, name: String, group: String? = nil,
        status: Status = .idle, lastActivity: Date? = nil, tabs: [WorkspaceTab] = [], colorHex: String? = nil,
        colorName: String? = nil, isPinned: Bool = false, isUnread: Bool = false, waiting: Waiting? = nil,
        branch: String? = nil, directory: String? = nil, icon: String? = nil, isCreating: Bool = false,
        groupDetail: WorkspaceGroup? = nil, actions: WorkspaceActions = .standard, publicID: String? = nil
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
        self.colorName = colorName
        self.isPinned = isPinned
        self.isUnread = isUnread
        self.waiting = waiting
        self.branch = branch
        self.directory = directory
        self.icon = icon
        self.isCreating = isCreating
        self.groupDetail = groupDetail
        self.actions = actions
        self.publicID = publicID
    }

    public var needsYou: Bool {
        if case .needsYou = status { true } else { false }
    }

    enum CodingKeys: String, CodingKey {
        case id, macID, macName, name, group, status, lastActivity, tabs, colorHex, colorName, isPinned, isUnread
        case waiting, branch, directory, icon, isCreating, groupDetail, actions, publicID
    }

    /// A copy saved before a field existed still loads (a list keeps its rows on disk).
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            macID: try values.decode(Mac.ID.self, forKey: .macID),
            macName: try values.decode(String.self, forKey: .macName),
            name: try values.decode(String.self, forKey: .name),
            group: try values.decodeIfPresent(String.self, forKey: .group),
            status: try values.decodeIfPresent(Status.self, forKey: .status) ?? .idle,
            lastActivity: try values.decodeIfPresent(Date.self, forKey: .lastActivity),
            tabs: try values.decodeIfPresent([WorkspaceTab].self, forKey: .tabs) ?? [],
            colorHex: try values.decodeIfPresent(String.self, forKey: .colorHex),
            colorName: try values.decodeIfPresent(String.self, forKey: .colorName),
            isPinned: try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false,
            isUnread: try values.decodeIfPresent(Bool.self, forKey: .isUnread) ?? false,
            waiting: try values.decodeIfPresent(Waiting.self, forKey: .waiting),
            branch: try values.decodeIfPresent(String.self, forKey: .branch),
            directory: try values.decodeIfPresent(String.self, forKey: .directory),
            icon: try values.decodeIfPresent(String.self, forKey: .icon),
            isCreating: try values.decodeIfPresent(Bool.self, forKey: .isCreating) ?? false,
            groupDetail: try values.decodeIfPresent(WorkspaceGroup.self, forKey: .groupDetail),
            actions: try values.decodeIfPresent(WorkspaceActions.self, forKey: .actions) ?? .standard,
            publicID: try values.decodeIfPresent(String.self, forKey: .publicID)
        )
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
    /// One Mac's workspaces, or every Mac's (nil): the connected Macs', then the last known
    /// workspaces of each Mac that is not connected.
    public var macID: Mac.ID?
    /// Matches the workspace's name, branch, folder, Mac name and its agent tabs' titles. Empty: no filter.
    public var search: String
    /// How the rows under Needs You and Pinned are ordered.
    public var grouping: Grouping

    /// The order of the rows that are neither waiting on the person nor pinned.
    public enum Grouping: String, Sendable, Equatable, CaseIterable {
        /// The Mac's own sidebar order when the Mac gives one, else most recent activity first.
        case none
        /// Rows of the same folder together.
        case folder
    }

    public init(macID: Mac.ID? = nil, search: String = "", grouping: Grouping = .none) {
        self.macID = macID
        self.search = search
        self.grouping = grouping
    }

    public static let all = WorkspaceQuery()
}

/// The workspaces of the account's Macs.
@MainActor
public protocol WorkspaceRepository: AnyObject {
    /// A paged, live list of the workspaces matching `query`, in the order the list shows them:
    /// the ones that need the person, then the pinned ones, then the rest (`query.grouping`; a
    /// group's workspaces together), then each not-connected Mac's last known workspaces, Mac by Mac.
    /// A workspace whose place changes (it starts needing the person, it is pinned) is sent as a
    /// `ListChange.move`.
    func list(_ query: WorkspaceQuery) -> any WorkspaceList
    /// What a Mac's workspaces can do from this phone (`WorkspaceEdits.swift`). Default: a terminal
    /// workspace, nothing else.
    func capabilities(on macID: Mac.ID) -> WorkspaceCapabilities
    /// Creates the workspace `request` describes and returns it. Instant: no form. Default:
    /// `create(on:)` for a plain request, a refusal for any other.
    func create(_ request: WorkspaceRequest) async throws(UserFacingError) -> Workspace
    /// One row of the Mac's workspace menu. Default: a refusal (a workspace lists what it takes
    /// in ``Workspace/actions``).
    func apply(_ edit: WorkspaceEdit, to id: Workspace.ID) async throws(UserFacingError)
    /// One row of the Mac's workspace group menu. Default: a refusal.
    func apply(_ edit: WorkspaceGroupEdit, on macID: Mac.ID) async throws(UserFacingError)
    /// Creates a workspace on a Mac and returns it. Instant: no form.
    func create(on macID: Mac.ID) async throws(UserFacingError) -> Workspace
    func rename(_ id: Workspace.ID, to name: String) async throws(UserFacingError)
    func close(_ id: Workspace.ID) async throws(UserFacingError)
    /// How many workspaces wait on the person, for the tab's badge.
    func needsYouCount() -> AsyncStream<Int>
    /// The tabs of one workspace, live (`WorkspaceTabs.swift`). The same object for a workspace
    /// each time, so an open screen and a reopened one share selection and pending changes.
    /// Nil when this source cannot show a workspace's tabs yet; the default.
    func tabs(of workspace: Workspace) -> (any WorkspaceTabs)?
    /// What the account's Macs offer for a new task, and the way to start one (`NewTask.swift`).
    /// The same object each time. Nil when this source cannot start a task; the default: the
    /// Workspaces tab then shows no New Task button.
    func newTask() -> (any NewTaskSource)?
}

extension WorkspaceRepository {
    public func tabs(of workspace: Workspace) -> (any WorkspaceTabs)? { nil }
    public func newTask() -> (any NewTaskSource)? { nil }
}

/// A paged, live list of workspaces. A name for the constrained port, not a protocol of its own:
/// a refining protocol cannot be handed on as `any PagedRepository<Workspace>` (the compiler fails
/// on that conversion), and every list goes through that one type.
public typealias WorkspaceList = PagedRepository<Workspace>
