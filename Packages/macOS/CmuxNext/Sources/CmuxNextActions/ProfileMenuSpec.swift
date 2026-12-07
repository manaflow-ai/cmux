// The sidebar profile menu (SIDEBAR-FOOTER-AND-SPACE-MENU amendment 2,
// Lawrence 2026-10-07): the footer's avatar control opens one menu, drawn on
// cmux's glass. Every row runs a registry action, so the palette, the CLI and
// the menu share one path. Titles live in ProfileActions.xcstrings; the rows'
// actions are in the Rust catalog (cmux-action-catalog).

/// What the profile menu holds, laid out as a concise account-and-app menu: the signed-in person's row
/// (clicking opens Settings > Accounts), an active Team submenu row right under it (team switcher plus
/// bound team management actions), New Workspace and New Window with their shortcuts, Settings…, Usage
/// (when available) and Check for Updates…, then Help and Sign Out (or Sign In). A row or action the
/// build does not register is left out, and a submenu with no row is left out (items whose feature does
/// not exist are omitted, not disabled).
///
/// Extensions, History, Bookmarks, Downloads, Developers, Cloud, New Tab and Incognito Window stay out:
/// the browser's More (⋮) menu, the File menu and the sidebar own them.
public nonisolated struct ProfileMenuSpec: Sendable {
    /// One plain row: an action, its menu-only title (nil keeps the
    /// action's own) and its symbol.
    public struct Row: Sendable, Hashable {
        public var action: ActionID
        public var title: String?
        public var symbol: String
    }

    /// New Workspace (⌘N) and New Window (⇧⌘N), under the account/team section: the File menu's own actions,
    /// their shortcuts shown.
    public var creation: [Row]
    /// Settings…: the one settings area. How cmux looks is its Appearance page;
    /// the menu has no second Personalization… row (David Beyer 2026-11-20).
    public var settings: Row
    /// Usage, alongside Settings… and Check for Updates… (and under Settings in `sidebar.profileMenu.style: "account"`):
    /// the usage page. Left out where the build has no usage to show.
    public var usage: Row
    /// Cloud, alongside Settings and Usage in the account menu.
    public var cloud: Row
    /// Check for Updates…, under Settings (Austin 2026-10-20): the app menu has it, and the
    /// profile menu is the sidebar's app menu.
    public var updates: Row
    /// Accounts…: what clicking the signed-in person row (or the signed-out profile row) runs.
    public var accounts: Row
    /// Management rows at the foot of the Team submenu, under a separator after the team switcher rows.
    /// Any action not bound in the registry is omitted.
    public var teamManagement: [Row]
    /// Help ›, above Sign Out: the Help menu's own rows.
    public var help: [ActionID]

    public init() {
        creation = [
            Row(action: "newTab", title: nil, symbol: "plus"),
            Row(action: "newWindow", title: nil, symbol: "macwindow"),
        ]
        settings = Row(action: "openSettings", title: nil, symbol: "gear")
        usage = Row(action: "chief.openUsage", title: Self.text("menu.profile.usage", "Usage"), symbol: "chart.bar")
        cloud = Row(action: "palette.openCloudPane", title: Self.text("menu.profile.cloud", "Cloud"), symbol: "cloud")
        updates = Row(action: "palette.checkForUpdates", title: nil, symbol: "arrow.down.circle")
        accounts = Row(action: "accounts.show", title: nil, symbol: "person.crop.circle")
        teamManagement = [
            Row(action: "accounts.show", title: Self.text("menu.profile.manageTeam", "Manage Team & Members…"), symbol: "person.2.badge.gearshape"),
            Row(action: "billing.openPortal", title: Self.text("menu.profile.billing", "Billing…"), symbol: "creditcard"),
            Row(action: "accounts.createTeam", title: nil, symbol: "person.3"),
        ]
        help = ["help.documentation", "palette.searchShortcuts", "updates.whatsNew", "sendFeedback"]
    }

    /// The Help row's title and symbol.
    public static var helpTitle: String { text("menu.profile.help", "Help") }
    public static let helpSymbol = "questionmark.circle"

    static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "ProfileActions", bundle: .localizedModule)
    }
}
