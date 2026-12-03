import Foundation
import Observation

/// A tab group on the Mac: a named, colored run of tabs in one pane.
public struct WorkspaceTabGroup: Identifiable, Sendable, Hashable, Codable {
    public var id: String
    /// Empty: the Mac shows the color only.
    public var name: String
    /// One of ``colors``, or a custom `#RRGGBB`.
    public var color: String
    /// An SF Symbol name or one emoji.
    public var icon: String?
    /// Collapsed in the Mac's tab strip.
    public var isCollapsed: Bool
    /// Saved on the Mac ("Pin Group"), so it can be reopened after it is closed.
    public var isSaved: Bool

    public init(
        id: String, name: String = "", color: String = "grey", icon: String? = nil,
        isCollapsed: Bool = false, isSaved: Bool = false
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.icon = icon
        self.isCollapsed = isCollapsed
        self.isSaved = isSaved
    }

    /// The Mac's group colors, in its menu's order.
    public static let colors = ["grey", "blue", "red", "yellow", "green", "pink", "purple", "cyan", "orange"]

    /// A palette color's name as the Mac's menu shows it ("Grey"); a custom color reads "Custom".
    public static func colorTitle(_ token: String) -> String {
        colors.contains(token) ? token.prefix(1).uppercased() + token.dropFirst() : "Custom"
    }

    /// The Mac's next group color: the first of its automatic order not in `used`, never blue or
    /// grey; grey when every one is used.
    public static func nextColor(used: Set<String>) -> String {
        ["red", "green", "yellow", "purple", "cyan", "orange", "pink"].first { !used.contains($0) } ?? "grey"
    }

    /// The group's name, else its color ("Red group").
    public var displayName: String {
        if !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        let color = color.hasPrefix("#") ? "Tab" : color.prefix(1).uppercased() + color.dropFirst()
        return "\(color) group"
    }
}

/// A change to a tab group, each one a row of the Mac's tab and group menus.
public enum WorkspaceTabGroupEdit: Sendable, Hashable {
    /// New Tab Group: a group of this tab alone.
    case create(tab: WorkspaceTab.ID)
    /// Add Tab to Group…: into a group of the same workspace.
    case add(tab: WorkspaceTab.ID, to: WorkspaceTabGroup.ID)
    /// Remove Tab from Group.
    case remove(tab: WorkspaceTab.ID)
    /// Rename Tab Group…
    case rename(WorkspaceTabGroup.ID, to: String)
    /// Set Tab Group Color…: one of ``WorkspaceTabGroup/colors``.
    case setColor(WorkspaceTabGroup.ID, String)
    /// Set Tab Group Icon… (an SF Symbol or one emoji), or Remove Tab Group Icon (nil).
    case setIcon(WorkspaceTabGroup.ID, String?)
    /// Collapse Tab Group / Expand Tab Group.
    case setCollapsed(WorkspaceTabGroup.ID, Bool)
    /// Pin Group / Unpin Group: saved on the Mac so it can be reopened.
    case setSaved(WorkspaceTabGroup.ID, Bool)
    /// Ungroup Tabs: the group goes, its tabs stay.
    case ungroup(WorkspaceTabGroup.ID)
    /// Close Tab Group: closes every tab in it.
    case close(WorkspaceTabGroup.ID)

    /// The Mac's menu title.
    public var title: String {
        switch self {
        case .create: "New Tab Group"
        case .add: "Add Tab to Group…"
        case .remove: "Remove Tab from Group"
        case .rename: "Rename Tab Group…"
        case .setColor: "Set Tab Group Color…"
        case let .setIcon(_, icon): icon == nil ? "Remove Tab Group Icon" : "Set Tab Group Icon…"
        case let .setCollapsed(_, collapsed): collapsed ? "Collapse Tab Group" : "Expand Tab Group"
        case let .setSaved(_, saved): saved ? "Pin Group" : "Unpin Group"
        case .ungroup: "Ungroup Tabs"
        case .close: "Close Tab Group"
        }
    }
}

/// What the workspace's Mac lets the phone do with its tabs right now.
public struct WorkspaceTabCapabilities: Sendable, Equatable {
    /// A kind the phone shows in the new-tab menu but the Mac can't open now.
    public struct Unavailable: Sendable, Equatable {
        public var kind: WorkspaceTab.Kind
        /// Why, in words a person reads ("Agents on this Mac aren't connected. Try again in a moment.").
        public var reason: String

        public init(kind: WorkspaceTab.Kind, reason: String) {
            self.kind = kind
            self.reason = reason
        }
    }

    /// The kinds the Mac opens for the phone, in the new-tab menu's order. The first is what
    /// closing the last tab, and a swipe past the last tab, create. Empty: not connected.
    public var creatable: [WorkspaceTab.Kind]
    public var unavailable: [Unavailable]
    /// Whether tabs can be renamed, moved, pinned, duplicated and grouped.
    public var canEdit: Bool

    public init(creatable: [WorkspaceTab.Kind] = [], unavailable: [Unavailable] = [], canEdit: Bool = false) {
        self.creatable = creatable
        self.unavailable = unavailable
        self.canEdit = canEdit
    }

    /// Nothing can be opened or changed: the Mac is not connected.
    public static let none = WorkspaceTabCapabilities()
}

/// One workspace's tabs, as its Mac lists them.
///
/// The screen reads `tabs`, `selectedTabID` and `capabilities` (the type is `Observable`: a view
/// that reads them is drawn again when they change) and asks for changes through the methods.
///
/// Every change is the adapter's to apply: it shows in `tabs` before the method's first
/// suspension (the person sees it at once), and when the Mac refuses it the adapter puts `tabs`
/// back as they were and throws what to tell the person, as one short line in `title`. The
/// screen keeps no copy of the tabs and never guesses the Mac's answer.
@MainActor
public protocol WorkspaceTabs: AnyObject, Observable {
    /// The workspace's tabs, in the order the Mac lists them (new tabs last).
    var tabs: [WorkspaceTab] { get }
    /// The tab to show: the one last selected here, else the Mac's own choice. Nil only without tabs.
    var selectedTabID: WorkspaceTab.ID? { get }
    var capabilities: WorkspaceTabCapabilities { get }

    /// Makes `id` the tab on screen, at once, and remembers it for the next visit.
    func select(_ id: WorkspaceTab.ID)
    /// Opens a tab on the Mac and returns it once the Mac lists it (it is in `tabs` by then).
    /// Nothing is added before the Mac answers. `group`: the new tab joins that group.
    func create(_ kind: WorkspaceTab.Kind, inGroup group: WorkspaceTabGroup.ID?) async throws(UserFacingError) -> WorkspaceTab
    /// Closes tabs. A closed tab that was selected hands the selection to its neighbor.
    func close(_ ids: [WorkspaceTab.ID]) async throws(UserFacingError)
    /// The programs running in the foreground of these tabs' terminals, other than their shells,
    /// unique and sorted: what a close would end. Empty when every shell is idle, and for a
    /// terminal that does not answer in time. Answers from what is already known when it can.
    func runningPrograms(in ids: [WorkspaceTab.ID]) async -> [String]
    /// Renames a tab. `title` is never empty.
    func rename(_ id: WorkspaceTab.ID, to title: String) async throws(UserFacingError)
    /// Moves a tab to `index` in `tabs`.
    func move(_ id: WorkspaceTab.ID, to index: Int) async throws(UserFacingError)
    func setPinned(_ pinned: Bool, for id: WorkspaceTab.ID) async throws(UserFacingError)
    /// Opens a copy of a tab next to it and returns it once the Mac lists it.
    func duplicate(_ id: WorkspaceTab.ID) async throws(UserFacingError) -> WorkspaceTab
    func editGroup(_ edit: WorkspaceTabGroupEdit) async throws(UserFacingError)
}

extension WorkspaceTabs {
    /// Opens a tab outside any group.
    public func create(_ kind: WorkspaceTab.Kind) async throws(UserFacingError) -> WorkspaceTab {
        try await create(kind, inGroup: nil)
    }

    public func tab(_ id: WorkspaceTab.ID) -> WorkspaceTab? { tabs.first { $0.id == id } }

    /// The group's member tabs, in tab order.
    public func members(of group: WorkspaceTabGroup.ID) -> [WorkspaceTab] {
        tabs.filter { $0.group?.id == group }
    }

    /// Every group in the workspace, in the order its first tab appears.
    public var groups: [WorkspaceTabGroup] {
        var seen: Set<WorkspaceTabGroup.ID> = []
        return tabs.compactMap(\.group).filter { seen.insert($0.id).inserted }
    }
}

/// The one line a person reads when the Mac would not open, close or change a tab.
///
/// An adapter builds its `UserFacingError` here from the Mac's (or the link's) own reason, so
/// every adapter says the same thing. The Mac's reason is often internal ("cwd is refused: a
/// remote WebSocket connection may use only a known project…"): it goes to the log as
/// `detail`, never to the screen.
public struct WorkspaceTabNotice: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        /// Opening a tab of a kind.
        case open(WorkspaceTab.Kind)
        /// Opening a copy of a tab of a kind (Duplicate Tab).
        case duplicate(WorkspaceTab.Kind)
        /// Closing the tab named `title`.
        case close(title: String)
        case rename(title: String)
        case move(title: String)
        /// A tab group action, by its menu title ("New Tab Group").
        case group(String)
        /// Another tab action: "Couldn't <verb> <title>."
        case other(verb: String, title: String)
    }

    /// The line to show.
    public let text: String
    /// The Mac's reason, for the log.
    public let detail: String

    public init(action: Action, macName: String, reason: String) {
        detail = reason
        text = Self.text(action: action, macName: macName, reason: reason)
    }

    /// The notice as the error a port throws.
    public var error: UserFacingError { UserFacingError(title: text, isRetryable: false) }

    /// Why a request failed, from the Mac's or the link's wording.
    enum Cause: Equatable {
        case folderNotAllowed, offline, gone, notAllowed, other
    }

    static func cause(of reason: String) -> Cause {
        let text = reason.lowercased()
        func any(_ words: [String]) -> Bool { words.contains { text.contains($0) } }
        if any(["cwd", "webroots", "known project", "working directory", "folder is not allowed", "outside the allowed"]) { return .folderNotAllowed }
        if any(["offline", "not connected", "disconnected", "no connection", "timed out", "timeout", "unreachable", "link is down", "network connection was lost"]) { return .offline }
        if any(["no longer", "not found", "no such workspace", "unknown workspace", "workspace is gone"]) { return .gone }
        if any(["not_admitted", "not admitted", "unauthorized", "forbidden", "permission denied", "not allowed", "refused"]) { return .notAllowed }
        return .other
    }

    static func thing(_ kind: WorkspaceTab.Kind) -> String {
        switch kind {
        case .agentChat: "an agent chat"
        case .terminal: "a terminal"
        case .browser: "a browser tab"
        }
    }

    static func text(action: Action, macName: String, reason: String) -> String {
        let cause = cause(of: reason)
        switch action {
        case let .open(kind), let .duplicate(kind):
            let thing = thing(kind)
            switch cause {
            case .folderNotAllowed:
                if kind == .agentChat { return "\(macName) doesn't allow agent chats in this folder from your iPhone yet." }
                return "Can't open \(thing) in this folder from your iPhone yet."
            case .offline: return "Connect to \(macName) first."
            case .gone: return "This workspace is no longer on \(macName)."
            case .notAllowed: return "\(macName) didn't allow \(thing) from your iPhone."
            case .other: return "Couldn't open \(thing) on \(macName)."
            }
        case let .group(actionTitle):
            switch cause {
            case .offline: return "Connect to \(macName) first."
            case .gone: return "This workspace is no longer on \(macName)."
            default: return "\(actionTitle.replacingOccurrences(of: "…", with: "")) didn't work on \(macName)."
            }
        case let .close(title), let .rename(title), let .move(title), let .other(_, title):
            let verb = switch action {
            case .rename: "rename"
            case .move: "move"
            case let .other(verb, _): verb
            default: "close"
            }
            switch cause {
            case .offline: return "Connect to \(macName) first."
            case .gone: return "This workspace is no longer on \(macName)."
            default: return "Couldn't \(verb) \(title)."
            }
        }
    }
}
