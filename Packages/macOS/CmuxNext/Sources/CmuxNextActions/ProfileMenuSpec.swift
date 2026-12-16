// The sidebar profile menu (SIDEBAR-FOOTER-AND-SPACE-MENU amendment 2,
// Lawrence 2026-10-07): the footer's avatar control opens one menu, drawn on
// cmux's glass. Every row runs a registry action, so the palette, the CLI and
// the menu share one path. Titles live in ProfileActions.xcstrings; the rows'
// actions are in the Rust catalog (cmux-action-catalog).

/// What the profile menu holds, laid out as a concise account-and-app menu: the signed-in person's row
/// (clicking opens Settings > Accounts), New Workspace and New Window with their shortcuts, Settings…,
/// Cloud, Usage (when available), Appearance › (Match System / Light / Dark), Send Feedback, Help › and
/// Check for Updates… (the app menu's own updater action, one click away), then at the foot Switch Team ›
/// (team switcher plus bound team management actions) and destructive red Sign Out (or plain Sign In when
/// signed out). Signed out, no placeholder "Default" profile row is shown above the actions. A row or action
/// the build does not register is left out, and a submenu with no row is left out (items whose feature does
/// not exist are omitted, not disabled).
///
/// Extensions, History, Bookmarks, Downloads, Developers, New Tab and Incognito Window stay out:
/// the browser's More (⋮) menu and the File menu own them.
public nonisolated struct ProfileMenuSpec: Sendable {
    /// One plain row: an action, its menu-only title (nil keeps the
    /// action's own) and its symbol.
    public struct Row: Sendable, Hashable {
        public var action: ActionID
        public var title: String?
        public var symbol: String
    }

    /// New Workspace (⌘N) and New Window (⇧⌘N): the File menu's own actions,
    /// their shortcuts shown.
    public var creation: [Row]
    /// Settings…: the one settings area. How cmux looks is its Appearance page;
    /// the menu has no second Personalization… row (David Beyer 2026-11-20).
    public var settings: Row
    /// cmux Cloud, alongside Settings… and Usage (PRIORITIES 1.14).
    public var cloud: Row
    /// Usage & Billing, alongside Settings… and Cloud (and under Settings in `sidebar.profileMenu.style:
    /// "account"`): the one page for the plan, model usage (the Chief's ledger one of its sections) and
    /// Cloud usage (`usage.open`). Leo, 2026-12-07: "the bottom left menu the usage should be directing to
    /// the more encompassing model usage/cloud billing maybe."
    public var usage: Row
    /// The same page through the Chief's own action, for an app whose action catalog (the pinned app FFI)
    /// does not have `usage.open` yet; left out, as before, where that build has no local Chief.
    public var usageFallback: Row
    /// Appearance ›: quick Match System / Light / Dark mode switcher right in the footer menu.
    public var appearance: [Row]
    /// Accounts…: what clicking the signed-in person row runs.
    public var accounts: Row
    /// Management rows at the foot of the Switch Team submenu, under a separator after the team switcher rows.
    /// Any action not bound in the registry is omitted.
    public var teamManagement: [Row]
    /// Send Feedback, top-level above Help: promoted out of the Help submenu for one-click access (#76542).
    public var feedback: Row
    /// Help ›: the Help menu's own rows.
    public var help: [ActionID]
    /// Check for Updates…, top-level under Help ›: the app menu's own updater action (`palette.checkForUpdates`), one
    /// click from the footer (https://github.com/manaflow-ai/cmux/issues/82854). The account menu
    /// (`sidebar.profileMenu.style: "account"`) keeps it in Help ›.
    public var updates: Row

    public init() {
        creation = [
            Row(action: "newTab", title: nil, symbol: "plus"),
            Row(action: "newWindow", title: nil, symbol: "macwindow"),
        ]
        settings = Row(action: "openSettings", title: nil, symbol: "gear")
        cloud = Row(action: "palette.openCloudPane", title: Self.text("menu.profile.cloud", "Cloud"), symbol: "cloud")
        usage = Row(action: "usage.open", title: Self.text("menu.profile.usage", "Usage"), symbol: "chart.bar")
        usageFallback = Row(action: "chief.openUsage", title: Self.text("menu.profile.usage", "Usage"), symbol: "chart.bar")
        appearance = [
            Row(action: "appearance.mode.system", title: Self.text("menu.profile.appearance.system", "Match System"), symbol: "circle.lefthalf.filled"),
            Row(action: "appearance.mode.light", title: Self.text("menu.profile.appearance.light", "Light"), symbol: "sun.max"),
            Row(action: "appearance.mode.dark", title: Self.text("menu.profile.appearance.dark", "Dark"), symbol: "moon"),
        ]
        accounts = Row(action: "accounts.show", title: nil, symbol: "person.crop.circle")
        teamManagement = [
            Row(action: "accounts.show", title: Self.text("menu.profile.manageTeam", "Manage Team & Members…"), symbol: "person.2.badge.gearshape"),
            Row(action: "billing.openPortal", title: Self.text("menu.profile.billing", "Billing…"), symbol: "creditcard"),
            Row(action: "accounts.createTeam", title: nil, symbol: "person.3"),
        ]
        feedback = Row(action: "sendFeedback", title: nil, symbol: "exclamationmark.bubble")
        help = ["help.documentation", "palette.searchShortcuts", "updates.whatsNew"]
        updates = Row(action: "palette.checkForUpdates", title: nil, symbol: "arrow.down.circle")
    }

    /// The Appearance row's title and symbol.
    public static var appearanceTitle: String { text("menu.profile.appearance", "Appearance") }
    public static let appearanceSymbol = "circle.lefthalf.filled"

    /// The Help row's title and symbol.
    public static var helpTitle: String { text("menu.profile.help", "Help") }
    public static let helpSymbol = "questionmark.circle"

    /// The Switch Team row's title and symbol.
    public static var switchTeamTitle: String { text("menu.profile.switchTeam", "Switch Team") }
    public static let switchTeamSymbol = "arrow.triangle.2.circlepath"

    static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "ProfileActions", bundle: .localizedModule)
    }
}
