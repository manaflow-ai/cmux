import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentIntegrations
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextPages
import CmuxNextServer
import CmuxNextSettings
import CmuxNextSettingsWindow
import CmuxNextTerminal
import Foundation

/// Owns Settings (Settings…, Cmd-, the app menu, the palette, `settings.open`). R82: Settings is
/// the React page (cmux-page://cmux.settings/, `SettingsPageProvider`), opened as an internal
/// page tab in the shown workspace (its own Settings tab, never another workspace's). One page view is kept and shown again on reopen, so a reopen
/// does not load the page again. Keyboard goes to the Keyboard Shortcuts page. With no main
/// window the request waits for one: a closed window comes back (or a new one opens) and the
/// first window that mounts a pane opens the tab (`windowDidShowContent`, called by
/// `WorkspaceContentController`).
@MainActor
final class SettingsWindowService: InternalPageProvider {
    unowned let services: AppServices

    init(services: AppServices) {
        self.services = services
    }

    /// Customize Menu…: Settings > Menus with `context`'s menu selected. Each open is a new route
    /// (`open`, which the page ignores), so it selects its menu again after the person picked another.
    func showMenus(_ context: ActionMenuContext) {
        menusOpens += 1
        try? show(section: nil, route: "#/settings/menus?focus=\(context.rawValue)&open=\(menusOpens)")
    }

    /// The window whose tab shows Settings, if any.
    var window: NSWindow? {
        services.pages.window(showing: .settings, windows: services.windows.controllers)?.window
    }

    /// The page kept warm for the next open: made, loaded and drawn at rest, taken at the key (``KeptPage``).
    private(set) lazy var kept = KeptPage(pool: services.pageHostPool, quiet: { [weak services] in services?.inputDispatch.inputQuiet(for: $0) == true }, size: { [weak services] in services?.newTabSpares.targetPaneSize },
                                          make: { [weak services] route in services.flatMap { PageFactory(services: $0).settingsPage(route: route) } })
    /// Customize Menu… opens so far (``showMenus(_:)``).
    private var menusOpens = 0
    /// The route the next page view opens on.
    private var pendingRoute: String?
    /// A show that waits for a main window with a workspace.
    private var waiting: (section: SettingsSection?, setting: String?, focus: Bool, route: String?)?
    /// Cached projection for the wallpaper grid in the host-lists payload.
    var backdropRowsCache = BackdropCatalogPageRowsCache()
    /// Settings > Menus' reads and writes (ContextMenusSettingsPage); one route, so its menus' JSON is built once per change.
    private(set) lazy var contextMenusRoute = ContextMenusPageProvider { [weak services] in
        guard let services, let settings = services.settings else { return nil }
        return ContextMenusSettingsPage(registry: services.registry, settings: settings)
    }
    /// Shared Billing summary provider so its in-memory stale-while-revalidate cache survives reopens.
    private(set) lazy var billingUsage = SettingsBillingUsage(cli: { [weak services] in await services?.bundledCLI.resolve() }, planName: { BillingStrings.planName($0) }, accountUsage: { [weak services] in guard let c = services?.cloud, c.isSignedIn else { return nil }; return await c.includedInference.accountUsage() }, cacheKey: { [weak services] in services?.cloud.auth.accountKey })
    var isWaiting: Bool { waiting != nil }

    /// Shows Settings on `section`, or on `setting` (a cmux.json key path, card or button
    /// `SettingsAnchor(key:)` knows, or a page-only place's route, ``SettingsPageAnchor``) with its highlight. An unknown setting is refused and opens
    /// nothing. `focus` false (automation) opens the tab without selecting it.
    /// `route` opens a page-only place instead (`#/settings/agents?focus=agents.add`, Settings >
    /// Agents' Add panel), with no section or setting.
    func show(section: SettingsSection?, setting: String? = nil, focus: Bool = true, route pageRoute: String? = nil) throws {
        guard services.settings != nil else { throw ActionFailure(message: RefusalStrings.settingsNotLoaded) }
        // task-owner: one read of the device list per opening (Settings > Devices)
        Task { [devices = services.devices] in await devices.refresh() }
        // task-owner: one read of this Mac's join status per opening (its consent switches)
        Task { [join = services.joinConsent] in await join.refresh() }
        if services.cloud.isSignedIn { billingUsage.prewarm() }
        let modelRoute = setting.flatMap { DeepLink.modelSettingsRoute(focus: $0) }
        let place = setting.flatMap(SettingsPageAnchor.init(key:))
        let layoutCardRoute = pageRoute == nil && modelRoute == nil && place == nil ? setting.flatMap(SettingsPageLayout.cardRoute) : nil
        let anchor = modelRoute == nil && place == nil && layoutCardRoute == nil ? setting.flatMap(SettingsAnchor.init(key:)) : nil
        if let setting, modelRoute == nil, place == nil, layoutCardRoute == nil, anchor == nil { throw ActionFailure.invalidTarget(RefusalStrings.noSuchSettingsEntry(setting)) }
        let target = anchor?.section ?? section
        if modelRoute == nil, layoutCardRoute == nil, target == .keyboard {
            let invocation = ActionInvocation(origin: focus ? .user : .cli)
            guard services.registry.perform("keybindings.open", invocation: invocation) else {
                throw ActionFailure(message: RefusalStrings.noWindowOpen)
            }
            return
        }
        let route = place?.route ?? pageRoute ?? layoutCardRoute ?? modelRoute ?? SettingsDeepLink.route(section: target, setting: setting)
        let asPage = services.settings.map { SettingsPresentationSetting().opensAsPage(in: $0.snapshot.root) } ?? false
        // A look's `window.settingsPresentation` "page", or a user run in a window with no pane to hold a tab (an empty
        // workspace, or Home; nxdog70: Cmd-, there showed nothing), shows Settings as the window's top page.
        if focus, let window = services.windows.active, asPage || !Self.holdsTab(window, services) {
            waiting = nil
            showTopPage(in: window, route: route)
            return
        }
        guard case let windows = services.windows, let window = windows.active, Self.hasPane(window) else {
            waiting = (target, setting, focus, pageRoute)
            if case let windows = services.windows, windows.restored, windows.controllers.isEmpty { windows.reopenOrCreateWindow() }
            return
        }
        waiting = nil
        pendingRoute = route
        let view = services.pages.show(.settings, in: window, focus: focus)
        if let route, let page = view?.content as? PageWebView { page.reopen(route: route) }
    }

    /// A window installed its workspace content or mounted a pane: a show that waited for a window
    /// with a pane runs now.
    func windowDidShowContent() {
        guard let request = waiting, let window = services.windows.active, Self.hasPane(window) else { return }
        waiting = nil
        try? show(section: request.section, setting: request.setting, focus: request.focus, route: request.route)
    }

    private static func hasPane(_ window: WindowController) -> Bool {
        window.workspaceContent.map { !$0.modelPanes.isEmpty } ?? false
    }

    /// Whether a Settings tab in `window` would be seen: the window shows (or can leave its top
    /// page for) a workspace with a pane, and Home does not stand for that workspace.
    private static func holdsTab(_ window: WindowController, _ services: AppServices) -> Bool {
        window.shownTopPage != .page(.settings) && window.holdsVisiblePageTab
    }

    /// Settings as `window`'s top page (one view per window, shown again on a repeat), on `route`.
    private func showTopPage(in window: WindowController, route: String?) {
        let pageRoute = TopPageRoute.page(.settings)
        if window.topPages.views[pageRoute] == nil { pendingRoute = route }
        TopPages.show(pageRoute, services: services, in: window.state)
        if let route, let page = (window.topPages.views[pageRoute] as? InternalPageView)?.content as? PageWebView { page.reopen(route: route) }
    }

    // MARK: InternalPageProvider

    var page: InternalPageID { .settings }
    var title: String { SettingsDeepLink.pageTitle }
    var symbol: String { "gearshape" }
    var icon: IconName? { .settings }

    /// The page that waits for this open when one does, else one made here; a second tab gets the next one.
    func makeView(for key: String, in window: WindowController?) -> NSView {
        let route = pendingRoute
        pendingRoute = nil
        return kept.view(for: key, route: route) ?? NSView()
    }

    func tabClosed(_ key: String) {
        kept.closed(key)
        services.settings?.endPreview()
    }

    // MARK: Host facts (the page's host lists)

    var rooms: [SettingsListRow]? {
        let local = services.machines.local
        guard local.supports(DaemonCapability.profiles.rawValue) else { return nil }
        let current = services.windows.active?.state.profileID ?? .defaultProfile
        return local.store.profiles.sorted { $0.index < $1.index }.map { room in
            SettingsListRow.space(id: room.id.rawValue, title: room.name, icon: room.icon, isActive: room.id == current)
        }
    }

    var machines: [SettingsListRow] {
        let machines = services.machines, personal = machines.local.store.personal, recorded = personal.sessionIcons.reduce(into: [String: String]()) { if let m = MachineRegistry.machineID(transport: $1.transport), $0[m] == nil { $0[m] = $1.id } } // one parse a rebuild, not one a row
        func icon(_ id: String) -> String? { (machines.anyDaemon(machine: id)?.store.registryID ?? recorded[id]).flatMap { personal.sessionIcon($0)?.icon } }
        let ssh = machines.ssh.map { session in
            SettingsListRow.machine(id: session.machineID, title: session.host.label, subtitle: session.host.destination.description,
                                    icon: icon(session.machineID), symbol: "server.rack", isActive: Self.isConnected(session.daemon.store.connectionState))
        }
        return ssh
    }

    private static func isConnected(_ state: DaemonConnectionState) -> Bool {
        if case .connected = state { true } else { false }
    }

    /// The Ghostty config file the terminals read (the first file
    /// libghostty loaded), else the default location.
    var ghosttyConfigPath: String {
        if let loaded = GhosttyRuntime.shared.loadedConfigFiles.first {
            return (loaded as NSString).abbreviatingWithTildeInPath
        }
        let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "~/.config"
        return base + "/ghostty/config"
    }

    var shellIntegration: String? { GhosttyRuntime.shared.shellIntegrationSettings?.mode }

    /// The window opacity the window shows (`ThemeScope.shownWindowOpacity`), so the unset slider
    /// sits where the window is: read through the active window's theme scope (the app scope when
    /// no window is open), which inherits the app theme unless a room overrides it.
    func derivedNumber(at path: [String]) -> Double? {
        path == WindowBackgroundSetting.opacityPath ? (services.windows.active?.themeScope ?? ThemeScope.app).shownWindowOpacity : nil
    }

    var browserProfiles: [SettingsBrowserProfileRow] {
        let profileService = services.browserProfiles
        let tabs = services.machines.allWorkspaces.flatMap { $0.0.screens.flatMap(\.panes).flatMap(\.tabs) }
        let tabCounts = tabs.reduce(into: [String: Int]()) { counts, tab in
            if tab.kind == .browser, tab.isFrontendOwned, !services.cache.browserTabs.isIncognitoTab(tab.id) { counts[profileService.profileID(ofTab: tab), default: 0] += 1 }
        }
        return profileService.ordered.map { r in
            SettingsBrowserProfileRow(id: r.id, name: r.name, color: r.color, icon: r.icon, isDefault: r.isDefault, source: r.source?["display_name"],
                                      openTabs: tabCounts[r.id, default: 0], proxy: r.proxy.map { .init(scheme: $0.scheme.rawValue, host: $0.host, port: $0.port, bypass: $0.bypass) })
        }
    }
}
