import AppKit
import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextApps
import CmuxNextControl
import CmuxNextDaemonService
import CmuxNextIcons
import CmuxNextPages
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextTerminal
import Foundation

/// App platform in the App (plans/cmux-next/app-platform.md section 13):
/// the client of the local daemon's app supervisor (`apps-v1`). The
/// supervisor owns installs, grants, storage and the app hosts; this service
/// mirrors them (`client`), serves the Mac-side app op families over the
/// provider channel once the control router exists, and owns the App
/// Store's and the app pages' tabs. Nothing here runs app code.
@MainActor
final class AppsService {
    unowned let services: AppServices
    let transport: DaemonAppsTransport
    let client: AppsClient
    let overlays: AppOverlayPresenter // app overlays (`presentation.overlay`), opened by the person only
    /// The control router once the socket starts.
    private(set) var controlRouter: ControlRouter?
    /// An App Store request made while no main window could hold it (S22:
    /// the App Store is never a window of its own); the first window that
    /// mounts a pane shows it (`windowDidShowContent`).
    private var waitingStore: (appID: String?, tab: AppStoreTab?, focus: Bool)?
    var isStoreWaiting: Bool { waitingStore != nil }
    /// App pages (`app:<id>`), one provider per app, registered on first open.
    private var appPages: [String: AppPanePage] = [:]
    /// The App Store page per tab key: React (apps-web-DESIGN.md), or native (Debug `apps.store.surface`).
    private var webStorePages: [String: PageWebView] = [:]
    private var nativeStorePages: [String: AppStoreNativeView] = [:]
    /// The route of the show running now, for the page it makes (``makeView(for:in:)``).
    private var pendingRoute: String?
    private var machineCatalog: MachineCatalogPublisher?
    init(services: AppServices) {
        self.services = services
        transport = DaemonAppsTransport(daemon: services.daemon, feeds: [.agentChats(), .systemCalendar(SystemCalendarChanges()), .media { [weak services] in services?.cache.pageRequests.sidebarSources.nowPlaying }], inventoryRoutes: { [weak machines = services.machines] in
            machines?.agentInventoryWatchRoutes() ?? []
        })
        client = AppsClient(transport: transport)
        overlays = AppOverlayPresenter(client: client)
    }

    /// Turning apps off (DisabledFeatures) makes the supervisor unreachable from this Mac: every mount ends on the
    /// supervisor, nothing mounts, every change is refused, and open app sections and pages show "Turned off by
    /// your organization".
    func applyPolicy(disabled: Bool) {
        // The mounts end on the supervisor first (in order on the client's chain); a reconnect remounts them.
        if disabled, transport.turnedOff == nil { client.suspendMounts() }
        transport.turnedOff = disabled ? RefusalStrings.turnedOffByOrganization : nil
    }

    func start() {
        client.start()
        client.followKeyBindings(in: services.registry) // the apps' catalog shortcuts, the binding table's app layer
        // task-owner: one off-main load of the bundled package directories and the scope table at launch
        Task { [client] in client.useBundledDirectories(await AppPlatformResources.bundledDirectories()) }
    }

    /// Serves app-side operations, admitted machine inventory reads and the
    /// Agent Memory app's search through the supervisor's verified-app provider channel.
    func attach(router: ControlRouter) {
        controlRouter = router
        let control: @Sendable (String, [String: JSONValue]) async throws(AppHostCapabilityError) -> JSONValue = { method, params throws(AppHostCapabilityError) in try await router.appControl(method, params) }
        let inventory = AgentCLICapabilityHandler { [weak machines = services.machines] in machines?.agentInventoryRoutes() ?? [] }
        let actionControl: @Sendable (String, [String: JSONValue], String) async throws(AppHostCapabilityError) -> JSONValue = { method, params, app throws(AppHostCapabilityError) in try await router.appControl(method, params, callerApp: app) }
        // The Agent Memory app's search, from the agent memory index while `agents.memory.enabled` is on.
        let memory = AgentMemorySearchHandler(enabled: { [weak services] in
            services?.settings?.snapshot.agentMemoryEnabled ?? false
        }, index: BundledAgentMemoryIndex.bundled())
        transport.provider.attach(AppHostCapabilities([ActionAppOps(control: actionControl), inventory, memory, ToastAppOps.inMainWindow(), AgentChatAppOps.sidebarChats(), PageAppOps(control: control, appControl: actionControl), CalendarAppOps(), EffectAppOps(sparks: { [weak services] terminal in EffectAppOps.target(terminal, among: services?.effectShownTerminals() ?? []) }, shake: { [weak services] in EffectAppOps.shakeHost(services?.windows.active?.window) }), MediaAppOps.card({ [weak services] in services?.cache.pageRequests.sidebarSources.nowPlaying.map { (MediaAppOps.Track(title: $0.title, artist: $0.artist, artwork: nil, isPlaying: $0.isPlaying, position: $0.position, duration: $0.duration, rate: $0.rate, positionDate: $0.positionDate, canPrevious: $0.canPrevious, canNext: $0.canNext, source: $0.app?.name), $0.artwork) } }, perform: { [weak services] command in let mapped: SidebarNowPlayingCommand = switch command { case .playPause: .playPause; case .previous: .previous; case .next: .next; case .seek(let seconds): .seek(seconds) }; services?.cache.pageRequests.sidebarSources.perform(mapped) })]))
        if machineCatalog == nil {
            machineCatalog = MachineCatalogPublisher { [weak machines = services.machines] in
                machines?.catalogSource()
            }
            machineCatalog?.start()
        }
    }

    /// Opens the App Store (palette "App Store", `appStore.show`): a user
    /// run shows it as the active window's App Store top page
    /// (TOP-SECTION-ITEMS-ARE-PAGES); automation, which never changes the
    /// view, opens it as a background tab (internal page `app-store`, one
    /// per window). `appID` opens that listing, `tab` a store tab (Discover,
    /// Installed). With no main window that can hold it, the request waits for
    /// one (a closed window comes back, or a new one opens), as Settings
    /// does: S22, the App Store never opens a window of its own. Nothing while it is hidden (`showsAppStore`).
    func showStore(appID: String? = nil, tab: AppStoreTab? = nil, focus: Bool = true) {
        guard services.settings?.snapshot.showsAppStore == true else { return }
        pendingRoute = AppStoreTab.route(appID: appID, tab: tab)
        let key = focus ? TopPages.show(.page(.appStore), services: services)
            : services.pages.show(.appStore, in: services.windows.active, focus: false)?.key
        if let key {
            // An open page moves to the route; a page this show made already opened on it.
            webStorePages[key]?.open(route: AppStoreTab.route(appID: appID, tab: tab))
            nativeStorePages[key]?.show(route: AppStoreTab.route(appID: appID, tab: tab))
            pendingRoute = nil
            waitingStore = nil
            return
        }
        pendingRoute = nil
        waitingStore = (appID, tab, focus)
        if case let windows = services.windows, windows.restored, windows.controllers.isEmpty { windows.reopenOrCreateWindow() }
    }

    /// The first window opened or a window mounted a pane: a request that
    /// waited runs again (a user run shows the top page as soon as a window
    /// exists; an automation run still waits until a pane can hold its tab).
    func windowDidShowContent() {
        guard let request = waitingStore else { return }
        showStore(appID: request.appID, tab: request.tab, focus: request.focus)
    }

    /// Opens an app (``AppOpenTarget``): its scene page as a tab of the active window (one per window), its web
    /// app as a browser tab in the active workspace, or a widget app's New Tab page, then runs `command` (one of
    /// the app's palette ops, by name or its last segment, for example an app's connectAccount) in it when
    /// given. User runs select and focus the tab; automation opens it without moving focus. Returns the command's run, whose failure the caller reports.
    @discardableResult
    func openApp(_ appID: String, command: String? = nil, focus: Bool = true, origin: ActionOrigin = .user) throws(AppsServiceError) -> ActionWork? {
        if let reason = client.unavailableReason { throw .unavailable(reason) }
        guard let app = client.app(appID), app.installed else { throw .unknownApp }
        guard app.enabled else { throw .disabled }
        switch AppOpenTarget(app) {
        case .scenePane:
            guard AppPanePage.opens(app), let provider = pageProvider(appID: appID) else { throw .noPage }
            try openPane(provider.page, in: services.windows.active, focus: focus, runningCommand: command != nil)
        case .web(let url):
            // A web app is a browser tab in the active workspace, through the one browser-open path
            // (`openBrowser`), so the browser's policy, engine and placement rules apply as for any tab.
            guard services.windows.active != nil else { throw .noWindow }
            let opened = services.registry.perform("openBrowser", invocation: ActionInvocation(
                arguments: ["url": .string(url.absoluteString)], origin: origin, focusRequested: focus))
            guard opened else { throw .noPage }
            return nil
        case .notDeployed: throw .notDeployed
        case .widget: // Its tile's New Tab page: a person's Cmd-T (`newTab`, needs no pane: the store has none), else the focused pane's.
            guard let window = services.windows.active else { throw .noWindow }
            guard origin == .user || window.focusedPane != nil, services.registry.perform(origin == .user ? "newTab" : NewTabPage.action, invocation: ActionInvocation(origin: origin, focusRequested: focus)) else { throw .noPage }
        case .none: guard let show = SidebarBridgeRules().nativePaneShowAction(appID), services.registry.perform(
            ActionID(rawValue: show), invocation: ActionInvocation(arguments: [:], origin: origin, focusRequested: focus)) else { throw .noPage }
        }
        guard let command else { return nil }
        guard let found = app.commands.first(where: { AppCommandPalette.Entry(app: app, command: $0).matches(command) }) else {
            throw .unknownCommand
        }
        return AppCommandPalette.run(AppCommandPalette.Entry(app: app, command: found), services: services, origin: origin)
    }

    /// Shows app page `page` in `window`. A background open (no focus, no command) that would leave the page
    /// hidden, a repeat whose tab already exists unselected or under a top page, refuses with `.needsFocus`
    /// instead of reporting success: the first background open still creates the tab.
    func openPane(_ page: InternalPageID, in window: WindowController?, focus: Bool, runningCommand: Bool) throws(AppsServiceError) {
        guard let window else { throw .noWindow }
        let pages = services.pages
        if !focus && !runningCommand {
            if window.shownTopPage == .page(page) { return }
            guard window.shownTopPage == nil else { throw .needsFocus }
            guard let content = window.content, window.holdsVisiblePageTab else { throw .noPane }
            for pane in content.panes.values {
                let selected = pane.stripModel.selectedID.flatMap { pages.page(ofTab: $0.rawValue) }
                if selected == page || pane.selectedTab?.page == page.rawValue { return }
            }
            if pages.window(showing: page, windows: [window]) != nil { throw .needsFocus }
        }
        guard pages.show(page, in: window, focus: focus) != nil else { throw .noPane }
    }

    /// The page provider of app `appID` (registered on first use): the app's own
    /// pane page; nil when the app has no page.
    func pageProvider(appID: String) -> (any InternalPageProvider)? {
        guard let app = client.app(appID), app.isActive, AppPanePage.opens(app) else { return nil }
        let provider = appPages[appID] ?? AppPanePage(appID: appID, apps: self)
        if appPages[appID] == nil {
            appPages[appID] = provider
            services.pages.register(provider)
        }
        return provider
    }
}

// MARK: InternalPageProvider (the App Store as a tab)

nonisolated extension InternalPageID {
    static let appStore = InternalPageID(rawValue: "app-store")
}

extension AppsService: InternalPageProvider {
    var page: InternalPageID { .appStore }
    var title: String { AppStoreTab.storeTitle }
    var symbol: String { "bag" }
    var icon: IconName? { .store }

    /// The App Store page on its show's route: React, or native under Debug `apps.store.surface`; no web bundles, an empty view.
    func makeView(for key: String, in window: WindowController?) -> NSView {
        if PageTunables.appStore.value == .native, case let registry = services.registry {
            let run = { (action: ActionID, key: String, value: String) in _ = registry.perform(action, invocation: ActionInvocation(arguments: [key: .string(value)], origin: .user)) }
            let store = AppStoreNativeView(client: client, changes: PageFactory(services: services).appsStoreProvider(), route: pendingRoute,
                                           open: { run("app.open", "app", $0) }, openLink: { run("openBrowser", "url", $0.absoluteString) })
            nativeStorePages[key] = store
            return store
        }
        guard let page = PageFactory(services: services).appsWebPage(route: pendingRoute ?? AppStoreTab.route(appID: nil, tab: nil)) else {
            return NSView()
        }
        webStorePages[key] = page
        return page
    }

    func tabClosed(_ key: String) {
        webStorePages.removeValue(forKey: key)?.close()
        nativeStorePages.removeValue(forKey: key)
    }

    /// The page keeps its own history (its fragment).
    func history(for key: String) -> (any PageHistory)? { nil }
}

@MainActor
extension AppServices {
    /// The terminals the windows show, for `effect.sparks` (`EffectAppOps.target`).
    func effectShownTerminals() -> [EffectShownTerminal] {
        let front = windows.active
        return SurfaceDiagnosticsReport.statuses(self).compactMap { row in
            guard let window = row.window.window, let key = row.pane.currentTabKey,
                  case .terminal(let entry)? = row.pane.existingContent(for: key) else { return nil }
            let (pane, surface) = (row.pane, entry.session.surfaceView)
            return EffectShownTerminal(window: window, view: surface, isFrontFocus: row.window === front && pane.isFocusedInWorkspace,
                                       terminal: { [weak self] in self?.locateTab(key, onMachine: pane.daemon.machineID)?.0.terminalResourceID?.rawValue },
                                       cursor: { surface.cursorRect })
        }
    }
}

enum AppsServiceError: Error {
    case unknownApp, noPage, noWindow, noPane, needsFocus, unknownCommand
    /// A remote pane whose instance is not running yet (install it with a deploy target).
    case notDeployed
    /// Installed but turned off.
    case disabled
    /// The supervisor cannot be reached (an older daemon, not connected yet, or turned off).
    case unavailable(AppsUnavailableReason)
}

