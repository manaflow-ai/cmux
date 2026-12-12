import Foundation

/// Localized strings for the swipe-in sidebar drawer and its modes (Resources/Localizable.xcstrings).
extension Strings {
    static var drawerOpen: String {
        String(localized: "sidebar.drawer.open", defaultValue: "Show Sidebar Drawer", bundle: .localizedModule)
    }

    static var drawerBack: String {
        String(localized: "sidebar.drawer.back", defaultValue: "Back to Workspaces", bundle: .localizedModule)
    }

    static var drawerModeThreads: String {
        String(localized: "sidebar.drawer.mode.threads", defaultValue: "Threads", bundle: .localizedModule)
    }

    static var drawerModeActivity: String {
        String(localized: "sidebar.drawer.mode.activity", defaultValue: "Activity", bundle: .localizedModule)
    }

    static var drawerModeInbox: String {
        String(localized: "sidebar.drawer.mode.inbox", defaultValue: "Inbox", bundle: .localizedModule)
    }

    static var drawerModeSpaces: String {
        String(localized: "sidebar.drawer.mode.spaces", defaultValue: "Spaces", bundle: .localizedModule)
    }

    static var drawerModeArchived: String {
        String(localized: "sidebar.drawer.mode.archived", defaultValue: "Archived", bundle: .localizedModule)
    }

    static var drawerSearchThreads: String {
        String(localized: "sidebar.drawer.search.threads", defaultValue: "Search threads…", bundle: .localizedModule)
    }

    static var drawerSearchActivity: String {
        String(localized: "sidebar.drawer.search.activity", defaultValue: "Search activity…", bundle: .localizedModule)
    }

    static var drawerSearchInbox: String {
        String(localized: "sidebar.drawer.search.inbox", defaultValue: "Search inbox…", bundle: .localizedModule)
    }

    static var drawerSearchSpaces: String {
        String(localized: "sidebar.drawer.search.spaces", defaultValue: "Search spaces…", bundle: .localizedModule)
    }

    static var drawerSearchArchived: String {
        String(localized: "sidebar.drawer.search.archived", defaultValue: "Search archived…", bundle: .localizedModule)
    }

    static var drawerFilterAgents: String {
        String(localized: "sidebar.drawer.filter.agents", defaultValue: "Agents", bundle: .localizedModule)
    }

    static var drawerFilterTerminals: String {
        String(localized: "sidebar.drawer.filter.terminals", defaultValue: "Terminals", bundle: .localizedModule)
    }

    static var drawerSectionNeedsAttention: String {
        String(localized: "sidebar.drawer.section.needsAttention", defaultValue: "Needs Attention", bundle: .localizedModule)
    }

    static var drawerSectionTerminals: String {
        String(localized: "sidebar.drawer.section.terminals", defaultValue: "Terminals", bundle: .localizedModule)
    }

    static var drawerSectionWorking: String {
        String(localized: "sidebar.drawer.section.working", defaultValue: "Working", bundle: .localizedModule)
    }

    static var drawerSectionUnread: String {
        String(localized: "sidebar.drawer.section.unread", defaultValue: "Unread", bundle: .localizedModule)
    }

    static var drawerSectionRecent: String {
        String(localized: "sidebar.drawer.section.recent", defaultValue: "Recent", bundle: .localizedModule)
    }

    static var drawerSectionWorkspaces: String {
        String(localized: "sidebar.drawer.section.workspaces", defaultValue: "Workspaces", bundle: .localizedModule)
    }

    static var drawerSectionArchived: String {
        String(localized: "sidebar.drawer.section.archived", defaultValue: "Archived", bundle: .localizedModule)
    }

    static var drawerEmptyThreads: String {
        String(localized: "sidebar.drawer.empty.threads", defaultValue: "No agent threads yet", bundle: .localizedModule)
    }

    static var drawerEmptyActivity: String {
        String(localized: "sidebar.drawer.empty.activity", defaultValue: "All caught up on activity", bundle: .localizedModule)
    }

    static var drawerEmptyInbox: String {
        String(localized: "sidebar.drawer.empty.inbox", defaultValue: "Inbox zero — nothing waiting", bundle: .localizedModule)
    }

    static var drawerEmptySpaces: String {
        String(localized: "sidebar.drawer.empty.spaces", defaultValue: "No workspaces open", bundle: .localizedModule)
    }

    static var drawerEmptyArchived: String {
        String(localized: "sidebar.drawer.empty.archived", defaultValue: "No archived threads", bundle: .localizedModule)
    }

    static var drawerEmptySearch: String {
        String(localized: "sidebar.drawer.empty.search", defaultValue: "No matches for this filter", bundle: .localizedModule)
    }

    static var drawerKindTerminal: String {
        String(localized: "sidebar.drawer.kind.terminal", defaultValue: "Terminal", bundle: .localizedModule)
    }

    static var drawerSwipeHint: String {
        String(localized: "sidebar.drawer.swipeHint", defaultValue: "Swipe back or press Escape", bundle: .localizedModule)
    }

    static var drawerClearSearch: String {
        String(localized: "sidebar.drawer.clearSearch", defaultValue: "Clear search", bundle: .localizedModule)
    }
}

extension SidebarDrawerMode {
    var title: String {
        switch self {
        case .threads: Strings.drawerModeThreads
        case .activity: Strings.drawerModeActivity
        case .inbox: Strings.drawerModeInbox
        case .spaces: Strings.drawerModeSpaces
        case .archived: Strings.drawerModeArchived
        }
    }

    var searchPlaceholder: String {
        switch self {
        case .threads: Strings.drawerSearchThreads
        case .activity: Strings.drawerSearchActivity
        case .inbox: Strings.drawerSearchInbox
        case .spaces: Strings.drawerSearchSpaces
        case .archived: Strings.drawerSearchArchived
        }
    }

    var emptyMessage: String {
        switch self {
        case .threads: Strings.drawerEmptyThreads
        case .activity: Strings.drawerEmptyActivity
        case .inbox: Strings.drawerEmptyInbox
        case .spaces: Strings.drawerEmptySpaces
        case .archived: Strings.drawerEmptyArchived
        }
    }
}

extension SidebarDrawerFilter {
    var title: String {
        switch self {
        case .all: Strings.priorityFilterAll
        case .needsAttention: Strings.priorityFilterWaiting
        case .unread: Strings.priorityFilterUnread
        case .working: Strings.priorityFilterRunning
        case .agents: Strings.drawerFilterAgents
        case .terminals: Strings.drawerFilterTerminals
        }
    }
}
