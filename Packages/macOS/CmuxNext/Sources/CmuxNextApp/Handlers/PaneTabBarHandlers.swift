import CmuxNextActions
import CmuxNextBridge
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextSettings
import CmuxNextWindowRules

/// Hide Tab Bar / Show Tab Bar and New Horizontal Tab (cx-soza): a pane's own
/// tab bar choice (``PaneTabBarChoices``, the only way a tab bar hides), and
/// a tab in the focused pane that turns its tab bar on first.
enum PaneTabBarHandlers {
    static let toggle: ActionID = "pane.toggleTabBar"
    static let newTab: ActionID = "newTab.horizontal"

    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        registry.bind(toggle, invoke: { invocation in
            guard let controller = ctx.paneController(invocation), !controller.isAppPane else { return }
            if let reason = noToggleReason(controller) { return ctx.refuse(reason) }
            controller.showTabBar(controller.hidesTabBar)
        })
        // The row reads as the change it makes (cx-5425v): Hide Tab Bar while the pane shows it,
        // else the catalog's Show Tab Bar. The CLI keeps `pane toggle-tab-bar`.
        ActionTargetTitles.set(toggle, in: registry) { invocation in
            ctx.paneController(invocation).flatMap { $0.hidesTabBar ? nil : PaneTabBarStrings.hide }
        }
        ActionTargetTitles.setPaletteTitle(toggle, in: registry) {
            ctx.services.windows.active?.focusedPane.flatMap { $0.hidesTabBar ? nil : PaneTabBarStrings.hide }
        }
        registry.bind(newTab, invoke: { invocation in
            guard let controller = ctx.paneController(invocation), !controller.isAppPane else { return }
            if let reason = noTabBarReason(controller) { return ctx.refuse(reason) }
            if controller.hidesTabBar { controller.showTabBar(true) }
            TabLifecycle.newTabOfPaneKind(ctx, invocation, inStrip: true)
        })
        // An app workspace's one pane shows its app without a tab bar (`app-screens-v1`).
        // After both binds: `bind` registers a fresh action and drops an earlier hide rule.
        // The Home Chief pane takes no new tab, and has no tab bar to show or hide while it holds
        // only Home (home-chief-pane.md H1).
        for id in [toggle, newTab] {
            let isToggle = id == toggle
            ActionTargetVisibility.hide(id, in: registry) { invocation in
                ctx.paneController(invocation).map { (isToggle ? noToggleReason($0) : noTabBarReason($0)) != nil } ?? false
            }
            // The palette, the CLI and MCP say why instead of reporting a run that did nothing.
            ctx.setTargetReason(id) { invocation in
                ctx.paneController(invocation).flatMap { isToggle ? noToggleReason($0) : noTabBarReason($0) }
            }
        }
    }

    /// Why `controller` takes no new tab, or nil (Rust's `tabs::panes::tab_bar`).
    static func noTabBarReason(_ controller: PaneController) -> String? {
        reason(tabBar(controller)?.newTab)
    }

    /// Why `controller`'s tab bar cannot be shown or hidden, or nil: an app's pane has none, and
    /// neither has the Home Chief pane while it holds only Home.
    static func noToggleReason(_ controller: PaneController) -> String? {
        reason(tabBar(controller)?.toggle)
    }

    private static func tabBar(_ controller: PaneController) -> WindowRules.TabBar? {
        WindowRules().tabBar(appPane: controller.isAppPane, pinnedDock: controller.isPinnedDockPane,
                             pinnedDockHidesTabBar: controller.pinnedDockHidesTabBar)
    }

    private static func reason(_ key: String?) -> String? {
        key.flatMap { ["appPaneHasNoTabBar": RefusalStrings.appPaneHasNoTabBar, "chiefPaneHasNoTabBar": RefusalStrings.chiefPaneHasNoTabBar][$0] }
    }
}

extension PaneController {
    /// An app workspace's pane: it never shows a tab bar.
    var isAppPane: Bool { daemon.store.workspace(containing: pane.handle)?.app != nil }

    /// A pane of a pinned dock (the Home Chief pane, `pinned-dock-v1`): it takes no new tab (what Home
    /// opens goes beside it) and never closes; it shows no tab bar while it holds only Home.
    var isPinnedDockPane: Bool { pinnedDock != nil }

    /// A pinned dock's pane that holds only its pinned tab: no tab bar (``DockColumn/hidesTabBar(shownTabs:)``).
    var pinnedDockHidesTabBar: Bool { pinnedDock?.hidesTabBar(shownTabs: pane.tabs.count) ?? false }

    /// A pane of a pinned dock that takes no other tab (`allow_tabs` off): no tab drops on its strip.
    /// Home's dock takes tabs (Leo 2026-10-21), so this is only a dock the person closed to tabs.
    var isClosedPinnedDockPane: Bool { pinnedDock.map { !$0.takesTabs } ?? false }

    /// A pane of Home's pinned dock while it takes tabs: a tab made there stays there, so what Home
    /// opens beside itself is made there and then moved to a column on its right (``HomeDockOpens``).
    var isOpenPinnedDockPane: Bool { pinnedDock?.allowsTabs == true }

    /// The pinned dock this pane is in, if any.
    private var pinnedDock: DockColumn? { daemon.store.pinnedDock(holding: pane.handle) }

    /// The pane's strip at `shownTabs` tabs (its daemon tabs by default): its own Show or Hide Tab Bar, else `tabs.stripVisibility` (Rust's `tabs::panes::strip`).
    func strip(shownTabs: Int? = nil) -> WindowRules.Strip { WindowRules().strip(visibility: DesignSettings.shared.tabStripVisibility.rawValue, choice: services.paneTabBars.choice(for: paneKey), shownTabs: shownTabs ?? pane.tabs.count) }
    var hidesTabBar: Bool { !strip().shown } // whether the pane hides its tab bar now

    /// Shows or hides this pane's tab bar now: a hide is always the pane's choice, a show only while `tabs.stripVisibility` hides it.
    func showTabBar(_ shown: Bool) {
        services.paneTabBars.set(shown ? (strip().shownBySetting ? nil : true) : false, for: paneKey)
        apply(snapshot())
    }
}

/// The toggle's title while the pane shows its tab bar (Handlers.xcstrings).
enum PaneTabBarStrings {
    static var hide: String { String(localized: "paneTabBar.hide", defaultValue: "Hide Tab Bar", table: "Handlers", bundle: .module.inAppLanguage) }
}
