import CmuxAgentBrands
public import CmuxNextDesign
public import CmuxNextIcons
public import Foundation

/// How a layout item draws. The sidebar knows built-ins; the App resolves
/// workspace, tab, room and other references (`SidebarModel.itemInfo`).
public nonisolated struct SidebarItemInfo: Hashable, Sendable {
    public var title: String
    /// SF Symbol name, drawn when `icon` is nil (a third-party app's symbol).
    public var symbol: String
    /// The cmux icon registry name the item draws.
    public var icon: IconName?
    /// A swatch instead of the plain glyph tint.
    public var color: GroupColor?
    /// Count shown trailing (notifications, unread).
    public var badge: Int?
    /// The window shows this item (Home, a pinned workspace).
    public var isActive: Bool
    /// A pinned workspace in the sidebar's multi-selection, not the shown one: drawn with the secondary
    /// selection fill, as its list row would be. The region sets it (`SidebarRegionView.selectedWorkspaces`).
    public var isSecondarySelected = false
    /// The reference no longer resolves (a closed workspace): drawn dimmed.
    public var isMissing: Bool
    /// Not drawn at all (a hidden app, D55); the item stays in the layout.
    public var isHidden: Bool
    /// The item's action shortcut as menus show it (`⌘,`), for the tooltip.
    public var shortcut: String?
    /// A caller-supplied tooltip, used for transient rows whose title is only a short state word.
    public var tooltip: String?
    /// The shorter caption a tile draws under its glyph; nil uses `title`.
    public var caption: String?
    /// An agent's brand mark (`AgentBrandID`), drawn instead of `icon` (a Recents chat).
    public var brand: String?
    /// A stable per-session fallback color when the harness has no registered mark.
    public var agentColor: GroupColor?
    /// One emoji the item draws as its glyph (a workspace's emoji icon), before `brand` and `icon`.
    public var emoji: String?
    /// A workspace's favicon (its page's or the user's stored image), drawn untinted before `emoji`.
    public var favicon: SidebarFavicon?
    /// A workspace with no icon of its own and no favicon (WORKSPACE-ROWS-NO-DEFAULT-ICON): a look
    /// with a title draws no glyph; an icon-only look and a tile draw the title's first letter.
    public var textOnly = false
    /// The item's icon is its workspace's shown tab's (``SidebarWorkspace/iconFromShownTab``), not the workspace's own.
    public var iconFromShownTab = false
<<<<<<< Updated upstream
    /// A workspace in Pinned drawn as a row: a pin leads it, before its icon and title (#63247).
=======
    /// A pin leading the row, before its icon and title. The sidebar's own rows leave it off: a pinned workspace leads
    /// as its list row does (Leo 2026-11-23, ask c-b5d3e0efb6: "it puts a symbol at the left").
>>>>>>> Stashed changes
    public var leadingPin = false
    /// The open workspace a workspace tile names: its row shows a workspace row's hover controls, the ✕, the ⋮ and
    /// Unpin (`SidebarItemRowView+HoverActions`). Nil for every other item.
    public var workspace: WorkspaceID?
    /// The open workspace's own row, as the workspace list maps it (`SidebarMapping.row`): a pinned
    /// workspace row opens the list's workspace hover card from it, the card a list row shows. Nil for
    /// every other item.
    public var workspaceRow: SidebarWorkspace?
    /// The blue unread dot instead of a count, in every look (Home's unread conversations): a row
    /// draws a workspace row's dot on the trailing column, an icon look dots its glyph in the same blue.
    public var unreadDot = false
    /// The current profile's avatar (SIDEBAR-FOOTER-AND-SPACE-MENU
    /// amendment 2): an icon-only item with an avatar draws its initial in
    /// a circle, and a click opens the profile menu.
    public var avatar: SidebarAvatar?
    /// A workspace item's merged status (its row's `activity`), drawn by the shared indicator.
    public var activity: StatusIndicatorState = .idle
    /// The winning report's style hint; nil uses `appearance.statusIndicator.style`.
    public var activityStyle: StatusIndicatorStyle?
    /// Levels the row's glyph and title step in under the item before it (a Chief subagent under
    /// the Chief entry); the inline, tile and icon-only looks ignore it.
    public var indent = 0
    /// What VoiceOver reads for the row; nil reads `title`. For a row whose title only makes sense
    /// under the item before it (a remote machine's room row names its machine here).
    public var accessibilityTitle: String?

    public init(title: String, symbol: String, icon: IconName? = nil, color: GroupColor? = nil, badge: Int? = nil, isActive: Bool = false,
                isMissing: Bool = false, isHidden: Bool = false, caption: String? = nil, shortcut: String? = nil, tooltip: String? = nil, brand: String? = nil,
                emoji: String? = nil) {
        self.icon = icon
        self.emoji = emoji
        self.brand = brand
        self.shortcut = shortcut
        self.tooltip = tooltip
        self.isHidden = isHidden
        self.caption = caption
        self.title = title
        self.symbol = symbol
        self.color = color
        self.badge = badge
        self.isActive = isActive
        self.isMissing = isMissing
    }

    /// The fallback mark color for an agent/session id. `GroupColor.unset` uses a stable hash, so
    /// the same session does not change color between launches or machines.
    public static func stableAgentColor(for id: String) -> GroupColor {
        GroupColor.unset(id: id)
    }

    /// The `brand` for a session's harness id (`codex`, `claude-sr`, `acp:gemini`): its catalog brand
    /// (`codex` draws the OpenAI mark), nil when the catalog has no mark for it. A raw harness id is not
    /// a brand id, so passing it straight to `brand` drew the generic glyph for Codex (Leo 2026-10-29).
    public static func agentBrand(forHarness harness: String?) -> String? {
        AgentBrandCatalog.brand(for: harness)?.rawValue
    }
}

/// A profile's avatar: the initial of its name in a tinted circle.
public nonisolated struct SidebarAvatar: Hashable, Sendable {
    /// The profile's name (tooltip and VoiceOver).
    public var name: String
    /// What the circle draws without a picture: the profile's initial, or up to
    /// two initials for the signed-in user.
    public var initial: String
    /// The profile's color; nil draws the theme accent.
    public var color: GroupColor?
    /// The signed-in user's picture (PNG, JPEG), drawn round in place of the initial.
    public var imageData: Data?
    /// The signed-in user's email: the control's tooltip, where it shows the avatar alone (Leo 2026-10-21).
    public var email: String?

    /// What hovering the control says: the email, else the name.
    public var toolTip: String { email ?? name }

    public init(name: String, color: GroupColor? = nil) {
        self.name = name
        self.initial = Self.initial(of: name)
        self.color = color
    }

    /// The signed-in cmux user: their picture, else their initials.
    public static func account(name: String, email: String? = nil, imageData: Data? = nil) -> SidebarAvatar {
        var avatar = SidebarAvatar(name: name)
        avatar.initial = initials(for: name)
        avatar.imageData = imageData
        avatar.email = email ?? (name.contains("@") ? name : nil)
        return avatar
    }

    /// Up to two initials: the first letters of the first and last words ("Leo Li" is "LL"), of an
    /// email's local part, else "?".
    public static func initials(for name: String) -> String {
        let local = name.contains("@") ? String(name.prefix { $0 != "@" }) : name
        let words = local.split(whereSeparator: \.isWhitespace).compactMap(\.first)
        guard let first = words.first else { return "?" }
        let letters = words.count > 1 ? [first, words[words.count - 1]] : [first]
        return String(letters).uppercased()
    }

    /// The first letter or digit of `name`, uppercased; "?" when it has none.
    public static func initial(of name: String) -> String {
        guard let first = name.first(where: { $0.isLetter || $0.isNumber }) else { return "?" }
        return String(first).uppercased()
    }
}

extension SidebarBuiltIn {
    /// SF Symbol of the built-in.
    public var symbol: String {
        switch self {
        case .home: "house" // the Chief's row keeps Home's house (Lucas 2026-11-23)
        case .settings: "gearshape"
        case .account: "person.crop.circle"
        case .notifications: "bell"
        case .history: "clock.arrow.circlepath"
        case .bookmarks: "bookmark"
        case .appStore: "bag"
        case .newTerminal: "apple.terminal"
        case .newBrowser: "globe"
        case .newAgentChat: "bubble.left.and.text.bubble.right"
        case .customize: "paintbrush"
        case .searchChats: "magnifyingglass"
        case .chief: "sparkles"
        case .automations: "clock.badge.checkmark"
        case .forum: "text.bubble"
<<<<<<< Updated upstream
        case .feed: "list.bullet.rectangle"
=======
>>>>>>> Stashed changes
        }
    }

    /// The built-in's cmux icon, or nil where its SF Symbol (``symbol``) draws.
    ///
    /// The Chief Activity item draws the pack's `sparkles` glyph, not the `agent.chief` crown (Lawrence
    /// 2026-11-23, msg 48175: "get rid of the crown"); the Chief's top row draws Home's house (#53281).
    public var icon: IconName? {
        switch self {
        case .home: .home
        case .settings: .settings
        case .account: .account
        case .notifications: .notification
        case .history: .history
        case .bookmarks: .bookmarkManager
        case .appStore: .store
        case .newTerminal: .terminalNew
        case .newBrowser: .browserNew
        case .newAgentChat: .agentChatNew
        case .customize: .theme
        case .searchChats: .search
        case .chief: .sparkles
        case .automations: .automation
        case .forum: .agentChatList
<<<<<<< Updated upstream
        case .feed: nil
=======
>>>>>>> Stashed changes
        }
    }

    /// The built-in a first-party app replaced (Home, App Store), whose look it keeps.
    public static func firstParty(appID: String) -> SidebarBuiltIn? {
        SidebarLayoutDocument.firstPartyApps.first { $0.value == appID }?.key
    }

    /// Localized title.
    public var title: String {
        switch self {
        case .home: SectionStrings.home
        case .settings: SectionStrings.settings
        case .account: SectionStrings.account
        case .notifications: SectionStrings.notifications
        case .history: SectionStrings.history
        case .bookmarks: SectionStrings.bookmarks
        case .appStore: SectionStrings.appStore
        case .newTerminal: SectionStrings.newTerminal
        case .newBrowser: SectionStrings.newBrowser
        case .newAgentChat: SectionStrings.newAgentChat
        case .customize: SectionStrings.customize
        case .searchChats: SectionStrings.searchChats
        case .chief: SectionStrings.chief
        case .automations: SectionStrings.automations
        case .forum: SectionStrings.forum
<<<<<<< Updated upstream
        case .feed: SectionStrings.feed
=======
>>>>>>> Stashed changes
        }
    }

    /// The short tile caption, where the title is too long for a tile.
    public var caption: String? {
        switch self {
        case .appStore: SectionStrings.appStoreCaption
        default: nil
        }
    }

    public var defaultInfo: SidebarItemInfo { SidebarItemInfo(title: title, symbol: symbol, icon: icon, caption: caption) }

<<<<<<< Updated upstream
    /// ``defaultInfo``, hidden for the App Store while it is hidden until it is ready, and for the Forum and the Feed
    /// while their experiments are off.
    /// - Parameters:
    ///   - showsStore: Whether the App Store shows (`CmuxConfigSnapshot.showsAppStore`, Labs on).
    ///   - showsForum: Whether the Forum shows (`CmuxConfigSnapshot.showsForum`, `experiments.forum` on).
    ///   - showsFeed: Whether the Feed shows (`CmuxConfigSnapshot.showsFeed`, `experiments.feed` on).
    /// - Returns: The built-in's presentation; the App Store's is hidden when `showsStore` is false, the Forum's
    ///   when `showsForum` is false, the Feed's when `showsFeed` is false.
    public func defaultInfo(showsStore: Bool, showsForum: Bool = false, showsFeed: Bool = false) -> SidebarItemInfo {
        var info = defaultInfo
        if self == .appStore, !showsStore { info.isHidden = true }
        if self == .forum, !showsForum { info.isHidden = true }
        if self == .feed, !showsFeed { info.isHidden = true }
=======
    /// ``defaultInfo``, hidden for the App Store while it is hidden until it is ready, and for the Forum while its
    /// experiment is off.
    /// - Parameters:
    ///   - showsStore: Whether the App Store shows (`CmuxConfigSnapshot.showsAppStore`, Labs on).
    ///   - showsForum: Whether the Forum shows (`CmuxConfigSnapshot.showsForum`, `experiments.forum` on).
    /// - Returns: The built-in's presentation; the App Store's is hidden when `showsStore` is false, the Forum's
    ///   when `showsForum` is false.
    public func defaultInfo(showsStore: Bool, showsForum: Bool = false) -> SidebarItemInfo {
        var info = defaultInfo
        if self == .appStore, !showsStore { info.isHidden = true }
        if self == .forum, !showsForum { info.isHidden = true }
>>>>>>> Stashed changes
        return info
    }
}

extension SidebarItemInfo {
    /// An icon's tooltip: the title, and the shortcut when there is one
    /// ("Settings (⌘,)").
    public var toolTip: String {
        tooltip ?? shortcut.map { SectionStrings.titleWithShortcut(title, $0) } ?? title
    }
}

extension SidebarItemInfo {
    /// What an item draws when the App supplied nothing: the built-in's own
    /// look, else its raw reference, dimmed.
    public static func fallback(for ref: LayoutItemRef) -> SidebarItemInfo {
        if let builtIn = ref.builtIn { return builtIn.defaultInfo }
        // First-party apps read as their former built-ins until the app
        // registry answers (R63/R64): Home stays "Home" at launch.
        if ref.kind == LayoutItemRef.appKind, let builtIn = SidebarBuiltIn.firstParty(appID: ref.value) {
            return builtIn.defaultInfo
        }
        let icon: IconName = switch ref.kind {
        case LayoutItemRef.workspaceKind: .workspace
        case LayoutItemRef.tabKind: .terminal
        case LayoutItemRef.roomKind: .space
        case LayoutItemRef.savedGroupKind: .folder
        case LayoutItemRef.urlKind: .browser
        case LayoutItemRef.appKind: .appGeneric
        default: .iconMissing
        }
        let symbol = IconCatalog.bundled.entry(for: icon)?.sf ?? "questionmark.square.dashed"
        return SidebarItemInfo(title: ref.value, symbol: symbol, icon: icon, isMissing: true)
    }

    /// `fallback(for:)` of the item's ref, titled with the label stored with
    /// the item (a closed workspace's last known name) when it has one. A
    /// workspace item the App has not described is a closed workspace
    /// (`closedWorkspace`): never drawn as its raw `<session>:<ws_…>`
    /// reference, also before the App's first pass at launch (#42372).
    public static func fallback(for item: LayoutItem) -> SidebarItemInfo {
        var info = fallback(for: item.ref)
        if info.isMissing, let label = item.label { info.title = label }
        if item.ref.kind == LayoutItemRef.workspaceKind, item.label == nil { info.isHidden = true }
        return info
    }

    /// A workspace item no open workspace answers: dimmed under its stored
    /// name, or hidden when it has none. Without a name it would be an
    /// anonymous workspace glyph whose click does nothing (a pin from an old
    /// daemon session; Lawrence 2026-10-21 "what are these 2 weird things"),
    /// titled with its raw reference (#42372: dozens of Pinned rows reading
    /// the same session UUID after a restore).
    /// The layout keeps it, so it draws again when its workspace comes back.
    public static func closedWorkspace(_ item: LayoutItem) -> SidebarItemInfo {
        fallback(for: item)
    }

    /// The ids of `sections`' items that draw nothing: an item `infos` hides,
    /// and one it does not describe whose fallback hides (a closed workspace
    /// with no stored name). The bands and the Cmd-1…9 order skip the same set.
    public static func hiddenItems(in sections: [LayoutSection], infos: [LayoutItemID: SidebarItemInfo]) -> Set<LayoutItemID> {
        var hidden = Set(infos.filter(\.value.isHidden).keys)
        for section in sections {
            // `fallback(for:)`'s rule, without making the info: an undescribed workspace with no stored name.
            for item in section.items where item.label == nil && item.ref.kind == LayoutItemRef.workspaceKind && infos[item.id] == nil {
                hidden.insert(item.id)
            }
        }
        return hidden
    }
}
