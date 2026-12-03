import Foundation

/// A group of workspaces in a Mac's sidebar, with what its header in the list draws.
public struct WorkspaceGroup: Identifiable, Sendable, Hashable, Codable {
    public var id: String
    public var name: String
    /// One of ``colors`` or `#RRGGBB`. Nil: no color.
    public var color: String?
    /// Collapsed on the Mac: the list shows the header and the count, not the rows.
    public var isCollapsed: Bool
    /// How many workspaces the group holds.
    public var count: Int

    public init(id: String, name: String, color: String? = nil, isCollapsed: Bool = false, count: Int = 0) {
        self.id = id
        self.name = name
        self.color = color
        self.isCollapsed = isCollapsed
        self.count = count
    }

    /// The Mac's nine workspace and group colors, in its menu's order.
    public static let colors = ["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"]

    /// A color's name in the menu ("Grey", "Blue").
    public static func colorTitle(_ name: String) -> String {
        name.prefix(1).uppercased() + name.dropFirst()
    }
}

/// What this phone may do to one workspace. A row's menus and swipe list only these, so a Mac that
/// cannot take an edit never shows it.
public struct WorkspaceActions: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let rename = WorkspaceActions(rawValue: 1 << 0)
    public static let close = WorkspaceActions(rawValue: 1 << 1)
    public static let pin = WorkspaceActions(rawValue: 1 << 2)
    /// Color and icon.
    public static let appearance = WorkspaceActions(rawValue: 1 << 3)
    /// Mark as read or unread.
    public static let read = WorkspaceActions(rawValue: 1 << 4)
    /// Clear a name the person typed, back to the Mac's own.
    public static let clearName = WorkspaceActions(rawValue: 1 << 5)
    /// Into, out of and between groups.
    public static let group = WorkspaceActions(rawValue: 1 << 6)
    /// Up, down, above, below, top, bottom.
    public static let move = WorkspaceActions(rawValue: 1 << 7)
    public static let sort = WorkspaceActions(rawValue: 1 << 8)
    public static let merge = WorkspaceActions(rawValue: 1 << 9)
    public static let duplicate = WorkspaceActions(rawValue: 1 << 10)
    /// Close Others, Close Above, Close Below, Close All.
    public static let closeMany = WorkspaceActions(rawValue: 1 << 11)
    /// New Workspace Above, Below, at Top, at Bottom.
    public static let createNear = WorkspaceActions(rawValue: 1 << 12)

    public static let standard: WorkspaceActions = [.rename, .close]
    public static let all = WorkspaceActions(rawValue: (1 << 13) - 1)
}

/// One row of the Mac's workspace menu, as the phone asks for it.
public enum WorkspaceEdit: Sendable, Hashable {
    public enum Move: Sendable, Hashable {
        case up, down, top, bottom
        case above(Workspace.ID)
        case below(Workspace.ID)
    }

    public enum Sort: String, Sendable, Hashable, CaseIterable { case name, lastUsed, directory }

    public enum CloseMany: Sendable, Hashable { case others, othersInGroup, below, above, all }

    case setPinned(Bool)
    /// One of ``WorkspaceGroup/colors``, or nil to reset.
    case setColor(String?)
    /// An SF Symbol name or one emoji, or nil to remove.
    case setIcon(String?)
    /// Every workspace of the Mac loses its color.
    case clearAllColors
    case setUnread(Bool)
    case clearName
    /// Into a group, or out of its group (nil).
    case moveToGroup(WorkspaceGroup.ID?)
    case moveToNewGroup(name: String)
    case move(Move)
    /// Sorts the workspace's Mac's workspaces.
    case sort(Sort)
    /// The workspace's tabs move into another workspace.
    case merge(into: Workspace.ID)
    case duplicate(withBrowserTabs: Bool)
    case close(CloseMany)
}

/// One row of the Mac's workspace group menu.
public enum WorkspaceGroupEdit: Sendable, Hashable {
    /// An empty group.
    case create(name: String)
    case rename(WorkspaceGroup.ID, to: String)
    /// One of ``WorkspaceGroup/colors``.
    case setColor(WorkspaceGroup.ID, String)
    case setCollapsed(WorkspaceGroup.ID, Bool)
    case collapseOthers(WorkspaceGroup.ID)
    case collapseAll
    case expandAll
    case clearAllColors
    case duplicate(WorkspaceGroup.ID)
    /// The group goes; its workspaces stay, ungrouped.
    case ungroup(WorkspaceGroup.ID)
    case closeAll(in: WorkspaceGroup.ID)
    case closeOthers(WorkspaceGroup.ID)
    /// The group goes; its workspaces stay open.
    case delete(WorkspaceGroup.ID)
}

/// A workspace to create.
public struct WorkspaceRequest: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case terminal
        case browser
        /// A terminal that starts this agent ("Claude").
        case agent(String)
        case agentChat
    }

    public enum Place: Sendable, Hashable {
        /// Where the Mac puts a new workspace.
        case automatic
        case top, bottom
        case above(Workspace.ID)
        case below(Workspace.ID)
        case inGroup(WorkspaceGroup.ID)
    }

    public var macID: Mac.ID
    public var kind: Kind
    /// The folder it opens in. Nil: the Mac's default.
    public var folder: String?
    public var place: Place

    public init(macID: Mac.ID, kind: Kind = .terminal, folder: String? = nil, place: Place = .automatic) {
        self.macID = macID
        self.kind = kind
        self.folder = folder
        self.place = place
    }

    /// Nothing beyond `WorkspaceRepository.create(on:)`.
    public var isPlain: Bool { kind == .terminal && folder == nil && place == .automatic }
}

/// What one Mac's workspaces can do from this phone.
public struct WorkspaceCapabilities: Sendable, Equatable {
    /// The kinds New Workspace can make, in the menu's order.
    public var kinds: [WorkspaceRequest.Kind]
    /// Folders workspaces were opened in lately, newest first, for Open Recent.
    public var recentFolders: [String]
    /// The Mac opens a workspace in a folder the person types.
    public var canOpenFolder: Bool
    /// The Mac has workspace groups this phone can create.
    public var canGroup: Bool
    /// The Mac's workspace groups, in its sidebar's order, the empty ones too.
    public var groups: [WorkspaceGroup]
    /// The Mac gives its sidebar order: the list follows it (and is titled Workspaces, not Recent).
    public var hasSidebarOrder: Bool

    public init(
        kinds: [WorkspaceRequest.Kind] = [.terminal], recentFolders: [String] = [], canOpenFolder: Bool = false,
        canGroup: Bool = false, groups: [WorkspaceGroup] = [], hasSidebarOrder: Bool = false
    ) {
        self.groups = groups
        self.kinds = kinds
        self.recentFolders = recentFolders
        self.canOpenFolder = canOpenFolder
        self.canGroup = canGroup
        self.hasSidebarOrder = hasSidebarOrder
    }

    public static let basic = WorkspaceCapabilities()
}

extension WorkspaceRepository {
    public func capabilities(on macID: Mac.ID) -> WorkspaceCapabilities { .basic }

    public func create(_ request: WorkspaceRequest) async throws(UserFacingError) -> Workspace {
        guard request.isPlain else {
            throw UserFacingError(title: "Couldn't create the workspace", message: "This Mac can't take that from this iPhone.", isRetryable: false)
        }
        return try await create(on: request.macID)
    }

    public func apply(_ edit: WorkspaceEdit, to id: Workspace.ID) async throws(UserFacingError) {
        throw UserFacingError(title: "Couldn't change the workspace", message: "This Mac can't take that from this iPhone.", isRetryable: false)
    }

    public func apply(_ edit: WorkspaceGroupEdit, on macID: Mac.ID) async throws(UserFacingError) {
        throw UserFacingError(title: "Couldn't change the group", message: "This Mac can't take that from this iPhone.", isRetryable: false)
    }
}
