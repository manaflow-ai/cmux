public import CmuxNextDesign
public import Foundation

/// One panel in the left sidebar drawer's mode rail.
///
/// Swiping horizontally past the leading edge of the workspace list (or clicking the drawer toggle)
/// opens the drawer beside its mode rail, giving fast access to agent threads, unified activity,
/// a terminal-friendly inbox, workspace spaces, and archived sessions.
public nonisolated enum SidebarDrawerMode: String, CaseIterable, Hashable, Sendable, Identifiable {
    case threads
    case activity
    case inbox
    case spaces
    case archived

    public var id: String { rawValue }

    /// Outline SF Symbol shown on an inactive rail tile.
    public var symbol: String {
        switch self {
        case .threads: "bubble.left.and.text.bubble.right"
        case .activity: "bell"
        case .inbox: "tray"
        case .spaces: "square.grid.2x2"
        case .archived: "archivebox"
        }
    }

    /// Filled SF Symbol shown on the active rail tile.
    public var activeSymbol: String {
        switch self {
        case .threads: "bubble.left.and.text.bubble.right.fill"
        case .activity: "bell.fill"
        case .inbox: "tray.fill"
        case .spaces: "square.grid.2x2.fill"
        case .archived: "archivebox.fill"
        }
    }

    /// Filter chips available in this mode's detail panel.
    public var filters: [SidebarDrawerFilter] {
        switch self {
        case .threads: [.all, .needsAttention, .unread, .working]
        case .activity: [.all, .needsAttention, .agents, .terminals, .unread]
        case .inbox: [.all, .needsAttention, .terminals, .agents]
        case .spaces: [.all, .needsAttention, .working]
        case .archived: [.all]
        }
    }

    /// Whether the header shows Mark All Read when markable rows are present.
    public var supportsMarkAllRead: Bool {
        switch self {
        case .threads, .activity, .inbox: true
        case .spaces, .archived: false
        }
    }
}

/// Filter chips inside a drawer mode's detail panel.
public nonisolated enum SidebarDrawerFilter: String, CaseIterable, Hashable, Sendable, Identifiable {
    case all
    case needsAttention
    case unread
    case working
    case agents
    case terminals

    public var id: String { rawValue }

    public func matches(_ item: SidebarDrawerItem) -> Bool {
        switch self {
        case .all: true
        case .needsAttention: item.needsAttention
        case .unread: item.unread
        case .working:
            if case .working = item.state { true } else { false }
        case .agents: item.kind == .agent || item.kind == .archivedChat
        case .terminals: item.kind == .terminal
        }
    }
}

/// One row displayed in a sidebar drawer mode.
public nonisolated struct SidebarDrawerItem: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable {
        case agent
        case terminal
        case workspace
        case archivedChat
    }

    public enum State: Hashable, Sendable {
        case needsYou
        case unread
        case working(since: Date?)
        case failed
        case ciFailing
        case idle
        case archived
    }

    public let id: String
    public var kind: Kind
    public var title: String
    public var subtitle: String?
    public var preview: String?
    public var state: State
    public var unread: Bool
    public var timestamp: Date?
    /// Registered agent brand identifier, when this row represents an agent chat.
    public var brand: String?
    public var agentColor: GroupColor?
    /// Section bucket key used for visual grouping inside a mode.
    public var sectionKey: String
    /// Pending tool permission id when this row can answer Allow / Deny inline.
    public var answerRequest: String?
    public var canMarkRead: Bool
    /// Identifier passed back when opening or acting on this item (session, tab, or workspace id).
    public var targetID: String
    /// Optional machine identifier for remote tabs or workspaces.
    public var machineID: String?

    public init(id: String, kind: Kind, title: String, subtitle: String? = nil, preview: String? = nil,
                state: State, unread: Bool = false, timestamp: Date? = nil, brand: String? = nil,
                agentColor: GroupColor? = nil, sectionKey: String = "recent", answerRequest: String? = nil,
                canMarkRead: Bool = false, targetID: String, machineID: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.preview = preview
        self.state = state
        self.unread = unread
        self.timestamp = timestamp
        self.brand = brand
        self.agentColor = agentColor
        self.sectionKey = sectionKey
        self.answerRequest = answerRequest
        self.canMarkRead = canMarkRead
        self.targetID = targetID
        self.machineID = machineID
    }

    public var needsAttention: Bool {
        switch state {
        case .needsYou, .failed, .ciFailing: true
        case .unread: unread
        case .working, .idle, .archived: false
        }
    }

    public func matchesQuery(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let needle = trimmed.lowercased()
        if title.lowercased().contains(needle) { return true }
        if subtitle?.lowercased().contains(needle) == true { return true }
        if preview?.lowercased().contains(needle) == true { return true }
        return false
    }
}
