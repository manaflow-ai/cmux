/// Kinds of objects an action can act on or take as an argument. Raw values
/// are the CLI's `--target <kind>:<id>` prefixes.
public nonisolated enum ActionTargetKind: String, CaseIterable, Sendable, Hashable, Codable {
    case tab
    case tabGroup = "tab-group"
    case pane
    case column
    case screen
    case screenGroup = "screen-group"
    case workspace
    case workspaceGroup = "workspace-group"
    case window
    /// A Cloud machine (`machine:vm-…`); the local daemon is `machine:local`.
    case machine
    /// A room (`room:default`, `room:prof_…`; plans/cmux-next/data-model.md;
    /// the daemon calls rooms profiles).
    case profile = "room"
    /// A browser profile (`browser-profile:default`, `browser-profile:<uuid>`;
    /// plans/cmux-next/data-model.md section 5).
    case browserProfile = "browser-profile"
    /// A bookmark or bookmark folder (`bookmark:bm_…`; plans/cmux-next/bookmarks.md).
    case bookmark
    /// An item of a sidebar section (`sidebar-item:itm_…`, or a built-in
    /// name such as `sidebar-item:home`; plans/cmux-next/sidebar-sections.md).
    case sidebarItem = "sidebar-item"
    /// A sidebar section (`sidebar-section:sec_…`).
    case sidebarSection = "sidebar-section"
    /// An agent chat by its acpmux session id, as the sidebar's Priority view lists it
    /// (`agent-chat:<session id>`). It stands in for a focused agent chat
    /// (`ActionContext.implied(byTargetKind:)`).
    case agentChat = "agent-chat"
}

extension ActionTargetKind {
    /// The kinds an object of this kind lies inside: a tab is in a pane, a
    /// column, a screen and a workspace. Surface coverage counts a tab
    /// menu row for a pane action, because the pane handlers resolve a tab
    /// target to its pane (`ActionSurfaceParityTests`).
    public nonisolated var containers: [ActionTargetKind] {
        switch self {
        case .tab: [.pane, .column, .screen, .workspace]
        case .pane: [.column, .screen, .workspace]
        case .column: [.screen, .workspace]
        case .screen, .tabGroup: [.workspace]
        default: []
        }
    }
}

/// A reference to one object: what the user right-clicked, what the CLI
/// named with `--target`, or what the palette picked.
public nonisolated struct ActionTargetRef: Sendable, Hashable, Codable, CustomStringConvertible {
    public let kind: ActionTargetKind
    public let id: String

    public init(kind: ActionTargetKind, id: String) {
        self.kind = kind
        self.id = id
    }

    /// Parses the CLI form `kind:id`.
    public init?(parsing text: String) {
        guard let colon = text.firstIndex(of: ":"),
              let kind = ActionTargetKind(rawValue: String(text[..<colon]))
        else { return nil }
        let id = String(text[text.index(after: colon)...])
        guard !id.isEmpty else { return nil }
        self.init(kind: kind, id: id)
    }

    public var description: String { "\(kind.rawValue):\(id)" }
}

/// Surfaces with a right-click menu. `ContextMenuCatalog` generates each
/// from the actions' placements; the registry renders them.
public nonisolated enum ActionMenuContext: String, CaseIterable, Sendable, Hashable, Codable {
    case tab
    case tabGroup
    /// A screen tab in the workspace's screen bar.
    case screen
    /// A screen group chip in the screen bar.
    case screenGroup
    case pane
    case workspaceRow
    case workspaceGroup
    case sidebarBackground
    /// The sidebar's new workspace (+) button: a click opens a workspace; its
    /// menu holds the other ways to make one (Leo 2026-11-22, a short decided list).
    case sidebarNew
    case terminalSelection
    case browserPage
    /// A link in a page (both engines; `BrowserHitMenu` in the App).
    case browserLink
    /// An image in a page.
    case browserImage
    /// Selected text in a page (not in an editable field).
    case browserSelection
    /// A Cloud machine's sidebar section header.
    case cloudMachine
    /// An SSH machine's sidebar section header.
    case sshMachine
    /// What every machine's sidebar section header offers (its icon), shown
    /// after that header's own menu (an SSH or Cloud machine's, else the sidebar's).
    case machineSection
    /// A tab strip's new tab (+) button: which kind of tab to open.
    case newTab
    /// A room dot in the sidebar.
    case profile
    /// A browser profile (the omnibar's profile badge, a Settings row).
    case browserProfile
    /// A bookmark or folder on the bookmarks bar.
    case bookmark
    /// The bookmarks bar's empty area.
    case bookmarksBar
    /// The bookmark manager page's more (⋮) button: the shown folder and the page's profile go as arguments.
    case bookmarkManager
    /// The screen bar's empty area or its new screen (+) button.
    case screenBar
    /// A row of the notifications panel.
    case notification
    /// An item of a docked sidebar section (Home, Settings, a pinned row).
    case sidebarItem
    /// The empty space of the sidebar's bottom band: Show for each piece hidden from it
    /// (cx-wab7m: the spaces dots, the profile button).
    case sidebarFooter
    /// The header of a titled sidebar section.
    case sidebarSection
    /// An agent chat's empty space: not a message, not a selection.
    case agentChat
    /// The window's own background where it shows: the gaps between panes and an empty workspace.
    case windowBackground
    /// The sidebar's Now Playing card (u2437): Play/Pause and its hide rows.
    case nowPlayingCard
    /// A row of the right sidebar's Files section: the explorer's actions on its selection
    /// (the right-clicked row, which the list selects first).
    case fileExplorerRow
    /// A row of the sidebar's Priority view: mark read, pin, snooze and archive its chat.
    case priorityRow
    /// A machine joined with a one-line token, in the right sidebar's Machines section (its "…"
    /// button): Check, Rotate Credential and Revoke.
    case joinedMachine
    /// A tab bar's empty area: the strip's or the vertical tab list's (Edge's and Chrome's
    /// vertical-tab menus: New Tab, the vertical tabs rows, Task Manager).
    case tabStrip
    /// A split's divider (its grab band, a hidden divider's too): Insert New, Hide or Show Divider. The menu passes
    /// the split as the rows' `split` argument.
    case divider

    /// The object a right-click in this context targets, if any.
    public var targetKind: ActionTargetKind? {
        switch self {
        case .tab: .tab
        case .tabGroup: .tabGroup
        case .screen: .screen
        case .screenGroup: .screenGroup
        // A terminal or page right-click targets its tab (the App passes the
        // tab; a tab names its pane).
        case .terminalSelection, .browserPage, .browserLink, .browserImage, .browserSelection: .tab
        case .pane, .newTab, .tabStrip: .pane
        case .workspaceRow: .workspace
        case .workspaceGroup: .workspaceGroup
        case .sidebarBackground, .sidebarNew, .sidebarFooter, .nowPlayingCard: nil
        // The explorer's actions act on its selection, not a target.
        case .fileExplorerRow: nil
        case .cloudMachine, .sshMachine, .machineSection, .joinedMachine: .machine
        case .profile: .profile
        case .browserProfile: .browserProfile
        case .bookmark: .bookmark
        case .bookmarksBar, .bookmarkManager, .screenBar, .notification: nil
        // The workspace whose background it is; a divider's workspace (its split goes as an argument).
        case .windowBackground, .divider: .workspace
        case .sidebarItem: .sidebarItem
        case .sidebarSection: .sidebarSection
        // The chat's tab (the App passes it).
        case .agentChat: .tab
        case .priorityRow: .agentChat
        }
    }

    /// The kinds of the objects this menu's target holds whose actions its rows offer, with the
    /// target as their place. The tab bar's empty area targets its pane and offers New Tab and
    /// Reopen Closed Tab, which act on the pane's tabs (Chrome's and Edge's tab strip menus), as does the + button's
    /// New Browser Tab; the handlers take the pane as the place. Surface coverage counts such a row for its action's
    /// target kind (`ActionSurfaceParityTests`). Every other menu's rows act on its target itself.
    public var contentKinds: [ActionTargetKind] {
        self == .tabStrip || self == .newTab ? [.tab] : []
    }
}
