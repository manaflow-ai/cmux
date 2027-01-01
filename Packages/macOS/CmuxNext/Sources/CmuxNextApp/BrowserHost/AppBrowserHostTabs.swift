import CmuxNextBrowser
import CmuxNextBrowserAutomation
import CmuxNextBrowserHost
import CmuxNextBrowserTabs
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import Foundation
import Observation
import WebKit

/// The app's browser tabs for the browser host: the tab list (`hello`,
/// `tab.announced`/`navigated`/`gone`), each Chromium tab's extension access
/// (`tab.access`), the WebKit driver's tab provider, and the agent mark.
///
/// Only the local daemon's workspaces, and no incognito tab: agents on this
/// machine drive tabs this machine's store owns. The tab list comes from one
/// observation per workspace (`listed`). While a host is linked, each listed tab
/// has its own observation (its record, its live page, its page installs:
/// `AppBrowserHostTabs+Following.swift`), so one page's title or load reports
/// that tab only; visibility is pushed with `refreshTabs(_:)` for the tabs that changed.
final class AppBrowserHostTabs: ProviderTabSource, ProviderAccessSource, AutomationTabProvider, ProviderAgentMarking, ProviderTabOpening {
    weak var services: AppServices?
    /// Extension access depends on manifests read from disk: computed again
    /// only when the profile's extension list or the page URL changes.
    private var accessMemo: [String: (extensions: [BrowserExtensionInfo], url: URL?, names: [String])] = [:]
    /// Hidden agent-driven WebKit tabs render here (``keepRendering(_:)``).
    let renderWindows = AgentRenderWindows()
    /// The announced tabs of each local workspace, one observation per workspace: a tab that comes or goes re-reads
    /// its own workspace only. The provider's one tracking read every pane's tab list, so each New Tab key cancelled
    /// and re-armed it over the whole session in the key's turn (CMD-T BUDGET 2026-11-10).
    var listed: ObservedItemsFeed<WorkspaceModel, WorkspaceTabs>?
    /// The listed tabs by id with their workspace ids, kept from the list's own changes (one workspace's change
    /// updates that workspace's tabs only): `providerTab(_:)`, `access(forTab:)`, `lists(_:)`, each tab's observation.
    var announced: [String: (model: TabModel, workspace: String)] = [:]
    /// Each workspace's listed tabs as the list gave them last (``listChanged(_:)`` compares against it).
    var listedByWorkspace: [String: WorkspaceTabs] = [:]
    /// While the provider follows the tabs (a host linked): each listed tab's own observation.
    var following: AppBrowserHostTabFollowing?

    init(services: AppServices) {
        self.services = services
    }

    /// Starts following the local workspaces (once, before the provider reads `providerTabs`).
    func start() {
        guard listed == nil, let services else { return }
        let store = services.daemon.store, windows = services.windows
        let listed = ObservedItemsFeed<WorkspaceModel, WorkspaceTabs>(
            list: { [weak store] in store?.workspaces }, id: { "\(ObjectIdentifier($0))" },
            // This workspace's own facts only (its window kind, its panes' tabs): no id lookup in the session.
            item: { [weak windows] workspace in workspace.tabs(of: .browser, hidden: windows.map { Self.hidesFromAgents(workspace, $0) } ?? true) },
            update: { [weak self] update in self?.listChanged(update) })
        self.listed = listed
        listed.start()
    }

    /// The list holds tab `targetID` (one id, no walk of the list). Observes the list.
    private func isListed(_ targetID: String) -> Bool {
        _ = listed?.observedItems
        return announced[targetID] != nil
    }

    /// The provider announces `tab` (the list follows the store by one main-actor turn). Observes the list.
    private func lists(_ tab: TabModel) -> Bool {
        _ = listed?.observedItems
        return announced[tab.id]?.model === tab
    }

    /// The listed tabs with their workspace ids, one turn behind the store: the host's view (`providerTabs`, the waits).
    private var localBrowserTabs: [(model: TabModel, workspace: String)] {
        (listed?.observedItems ?? []).flatMap { entry in entry.tabs.map { (model: $0, workspace: entry.workspace) } }
    }

    /// Tab `targetID` as the list will hold it, from the store's index for that one tab now (exact in the turn of
    /// a create or a close; no session walk): a browser tab of a local workspace, not incognito.
    func announceable(_ targetID: String) -> (model: TabModel, workspace: String)? {
        guard let services, let found = services.daemon.store.tab(id: targetID, of: .browser), !Self.hidesFromAgents(found.workspace, services.windows) else { return nil }
        return (found.tab, found.workspace.id)
    }
    /// Agents never see incognito tabs but those an agent session made in its own workspace (`AgentIncognitoSessions`).
    private static func hidesFromAgents(_ workspace: WorkspaceModel, _ windows: WindowManager) -> Bool {
        windows.isIncognito(workspace: workspace) && windows.agentIncognito.session(ofWorkspace: workspace.id) == nil
    }
    func isDrivable(_ targetID: String) -> Bool { announceable(targetID) != nil }
    /// The workspace that holds an announced tab (agent input routing).
    func workspaceID(ofTab targetID: String) -> String? { announceable(targetID)?.workspace }

    // MARK: ProviderTabSource

    /// Every listed tab now, unobserved: a pass over the list, for a change that names no tab (`refreshTabs()`).
    var providerTabs: [ProviderTab] {
        guard let services else { return [] }
        return localBrowserTabs.map { Self.providerTab($0, services) }
    }
    /// One listed tab, from that tab's own facts now (a show or a hide names its tab: no walk of the list).
    func providerTab(_ targetID: String) -> ProviderTab? { services.flatMap { services in announced[targetID].map { Self.providerTab($0, services) } } }
    static func providerTab(_ entry: (model: TabModel, workspace: String), _ services: AppServices) -> ProviderTab {
        let tab = entry.model, cache: TabContentCache = services.cache, page = cache.existingBrowser(tab.id)?.tab
        // A listed tab is the person's, or an agent session's own incognito one (by its workspace id: no tab lookup).
        let own = services.windows.agentIncognito.profile(forWorkspace: entry.workspace)
        return ProviderTab(
            targetID: tab.id, engine: engine(of: tab, page: page), workspace: entry.workspace,
            profile: (page?.profileID ?? own ?? services.browserProfiles.engineProfile(for: tab, incognito: false)).rawValue.uuidString,
            url: page?.state.url?.absoluteString ?? tab.url ?? "about:blank",
            title: page?.state.title ?? tab.titleText, visible: cache.isRendering(tab.id), inputScale: (page as? CEFTab)?.emulationInputScale ?? 1, touch: (page as? CEFTab)?.emulationTouch ?? false, incognito: own != nil)
    }

    /// The engine that renders the tab now: a Chromium record shown in
    /// WebKit (CEF missing) is a WebKit tab for the host.
    private static func engine(of tab: TabModel, page: (any BrowserTab)?) -> ProviderEngine {
        if page is WebKitTab { return .webkit }
        if page is CEFTab { return .cef }
        return tab.browserEngine == BrowserEngineTag.cef.rawValue ? .cef : .webkit
    }

    // MARK: ProviderAccessSource

    /// The interim extension rule (plans/cmux-next/passwords.md, section 3.4),
    /// reported to the host for display only: since #24413 it gates nothing.
    func access(forTab targetID: String) -> ProviderTabAccess {
        // The listed tab: no id lookup in the session; the list's turn on purpose (sent with the announce).
        access(targetID, model: announced[targetID]?.model)
    }

    /// The access of tab `targetID` with its listed model (`model`), read under the tab's own observation while
    /// followed: its page URL and its profile's extension list are observable.
    func access(_ targetID: String, model: TabModel?) -> ProviderTabAccess {
        guard let services else { return ProviderTabAccess(extensionHostAccess: false, userOverride: false, extensions: []) }
        let cache: TabContentCache = services.cache
        let override = cache.agentMayUseExtensionTab(targetID)
        let page = cache.existingBrowser(targetID)?.tab
        let profile = page?.profileID ?? model.map { services.browserProfiles.engineProfile(for: $0, incognito: false) } ?? .default
        guard let store = (page as? any BrowserExtensionActionHosting)?.extensionStore ?? cache.cef.extensionStore(for: profile) else {
            accessMemo[targetID] = nil
            return ProviderTabAccess(extensionHostAccess: false, userOverride: override, extensions: [])
        }
        let url = page?.state.url ?? model?.url.flatMap(URL.init(string:))
        let extensions = store.extensions
        let names: [String]
        if let memo = accessMemo[targetID], memo.extensions == extensions, memo.url == url {
            names = memo.names
        } else {
            names = AgentExtensionAccess.fromDisk.blockers(extensions, url: url).map(\.name)
            accessMemo[targetID] = (extensions, url, names)
        }
        return ProviderTabAccess(extensionHostAccess: !names.isEmpty, userOverride: override, extensions: names)
    }

    // MARK: ProviderAgentMarking

    /// Saved passwords never fill in a tab an agent drives, or in its popups.
    /// A live Chromium page that was not agent-driven may already hold a
    /// filled password, so it is rebuilt before any agent message reaches it
    /// (the relay waits for the new page).
    func agentWillDrive(targetID: String) {
        guard let services, isDrivable(targetID) else { return }
        if AppBrowserPage.markAgentDriven(targetID, services: services) {
            services.cache.rebuildForAgent(targetID)
        }
    }

    // MARK: AutomationTabProvider (WebKit driver). From the list, on purpose: the host calls a tab only after its announce.

    func automationTabs(all: Bool) -> [AutomationTab] {
        guard let services else { return [] }
        let cache: TabContentCache = services.cache
        return localBrowserTabs.compactMap { entry in
            guard let page = cache.existingBrowser(entry.model.id)?.tab as? WebKitTab else { return nil }
            return AutomationTab(tab: page, windowID: entry.workspace, isActive: cache.isRendering(entry.model.id))
        }
    }

    /// `tabs.open` from a WebKit session (browser-host.md, D12: the app
    /// picks the place, never the agent): a WebKit store tab in the
    /// background (``openSessionTab(_:url:)``), then its page. The session
    /// owns the tab: its end closes it (``endSessionTab(_:)``) unless it was
    /// kept. The driver navigates it.
    func openAutomationTab(url: URL?, place: AutomationTabPlace) async throws -> any BrowserAutomationWebKitTab {
        guard let services else { throw AutomationTabError.unavailable }
        let tab = try await openSessionTab(.webkit, url: nil, place: place)
        guard let page = services.cache.browser(for: tab)?.tab as? WebKitTab else {
            throw AutomationTabError.unavailable
        }
        return page
    }

    // MARK: ProviderTabOpening (Chromium sessions)

    /// `tabs.open` from a Chromium session: a Chromium store tab in the
    /// background. Its page starts when the host first attaches to it (the
    /// relay's prepare creates it hidden). An explicit Chromium request never
    /// becomes a WebKit tab: without Chromium it is refused.
    func openProviderTab(engine: ProviderEngine, url: String?, place: AutomationTabPlace) async throws(DriverError) -> String {
        guard engine == .cef else {
            throw DriverError(.unsupported, "tabs.open: WebKit tabs open through the WebKit driver")
        }
        do {
            return try await openSessionTab(.cef, url: url, place: place).id
        } catch {
            throw DriverError(.unsupported, "tabs.open: \(error.localizedDescription)")
        }
    }

    /// `tabs.open {incognito: true, session}`: a blank tab in the session's own profile and workspace (the host loads its page).
    func openIncognitoProviderTab(engine: ProviderEngine, session: String) async throws(DriverError) -> String {
        do { return try await openIncognitoSessionTab(engine == .cef ? .cef : .webkit, session: session, url: nil).id } catch {
            throw DriverError(.unsupported, "tabs.open: \(error.localizedDescription)")
        }
    }
    func openIncognitoSessionTab(_ engine: BrowserEngineTag, session: String, url: String?) async throws -> TabModel {
        try await openSessionTab(engine, url: url, incognito: session)
    }

    /// `session.ended` (or the host link closed): the workspace closes, then the profile ends (its contexts, stores go).
    func endIncognitoSession(_ session: String) async { await services?.windows.agentIncognito.end(session) }
    func endIncognitoSessions() async { await services?.windows.agentIncognito.endAll() }

    /// A store tab of `engine` for a browser session, in the background (the
    /// pane's active tab stays: every client reads it; no selection or focus
    /// changes), in ``sessionTabPane(_:place:)`` (`incognito`: that agent session's own workspace). Answers once the store shows it.
    private func openSessionTab(_ engine: BrowserEngineTag, url: String?, place: AutomationTabPlace = AutomationTabPlace(), incognito session: String? = nil) async throws -> TabModel {
        guard let services, case let browserTabs = services.cache.browserTabs else { throw AutomationTabError.unavailable }
        if engine == .cef, let reason = browserTabs.cefUnavailable() {
            throw AutomationTabError.chromiumUnavailable(BrowserTabService.message(reason))
        }
        let pane: PaneModel
        if let session { pane = try await services.windows.agentIncognitoPane(session: session) } else { pane = try sessionTabPane(browserTabs, place: place) }
        let placeholders = session == nil ? [] : pane.tabs.filter { $0.kind == .pty }.map(\.surface)
        guard browserTabs.isAvailable(in: pane) else { throw AutomationTabError.unavailable }
        let surface = try await browserTabs.open(BrowserEngineChoice(engine: engine), in: pane,
                                                 url: url ?? "about:blank", incognito: session.map { _ in true }, activate: false)
        for placeholder in placeholders { try? await services.daemon.connection?.closeTab(placeholder) }
        // The create reply can come before the store shows the tab, and the announced list follows the store.
        let appeared = try? await ControlDeadline.shared.run(method: "tabs.open", deadline: .now + .seconds(10)) { @MainActor [weak self] in
            for await found in ObservationStream({ [weak self] in services.locateTab(surface: surface).map { self?.lists($0) ?? false } ?? false }) where found { return true }
            return false
        }
        guard appeared == true, let tab = services.locateTab(surface: surface) else {
            throw AutomationTabError.unavailable
        }
        if session == nil, let id = place.groupSession,
           let owner = AgentBrowserGroups.Owner(source: "repl", session: id, label: place.groupLabel) {
            services.agentBrowserGroups.offer(tab, to: owner, services: services, newTab: true)
        }
        return tab
    }

    /// Where a session's new tab goes: beside its caller (`place`: its
    /// terminal's pane, else its workspace's), never the focused workspace;
    /// an unresolved or incognito caller is refused rather than redirected.
    /// With no caller, the active window's focused pane; else, when the window shows a page (Home, History: its workspace is
    /// parked, so no pane is focused), the default pane of the shown screen
    /// of the workspace under the page, the fallback `cmux browser open`
    /// uses (9d300f272470). The window keeps showing the page. Never an
    /// incognito pane, never another machine's workspace.
    func sessionTabPane(_ browserTabs: BrowserTabService, place: AutomationTabPlace) throws(AutomationTabError) -> PaneModel {
        if let pane = services?.daemon.store.callerPane(workspace: place.workspace, terminal: place.terminal), !browserTabs.isIncognitoPane(pane) { return pane }
        guard place.workspace == nil, place.terminal == nil else { throw .noPane }
        guard let services, let window = services.windows.active else { throw .noPane }
        let pane: PaneModel
        if let focused = window.focusedPane {
            pane = focused.pane
        } else {
            let state = window.state
            guard state.machineID == MachineRegistry.localID, let id = state.workspaceID,
                  let workspace = services.daemon.store.workspace(id: id) else { throw .noPane }
            let screen = workspace.screens.first { $0.id == state.activeScreenID } ?? workspace.screens.first
            guard let model = screen.flatMap({ $0.defaultPane.flatMap($0.pane) ?? $0.panes.first }) else { throw .noPane }
            pane = model
        }
        guard !browserTabs.isIncognitoPane(pane) else { throw .noPane }
        return pane
    }

    /// A hibernated tab a WebKit session calls is restored in the background
    /// and awaited (``AppBrowserPage/awakePage(_:page:cache:within:)``).
    func wakeIfHibernated(_ targetID: String) async {
        guard let services, isDrivable(targetID), let page = services.cache.existingBrowser(targetID)?.tab,
              page.engineKind == .webkit else { return }
        services.cache.hibernation?.noteAgentUse(targetID)
        _ = await AppBrowserPage.awakePage(targetID, page: page, cache: services.cache, within: AppBrowserPage.actionWait)
    }

    /// A WebKit tab no pane shows moves its chrome into an off-screen render
    /// window before a driver call (``AgentRenderWindows``); a pane that
    /// shows it later takes it back.
    func keepRendering(_ tab: any BrowserAutomationWebKitTab) async -> Bool {
        guard let services, let entry = services.cache.existingBrowser(tab.id.rawValue), (entry.tab as? WebKitTab) === tab else { return false }
        return renderWindows.keepRendering(tabID: tab.id.rawValue, chrome: entry.chrome ?? tab.contentView, webView: tab.webView)
    }
    func windowDidChangeOcclusion(_ window: NSWindow) { renderWindows.windowDidChangeOcclusion(window) }
    func keepRendering(tabID: String, needsAScreen: Bool = false) async { if let entry = services?.cache.existingBrowser(tabID) { await renderWindows.render(tabID: tabID, entry: entry, needsAScreen: needsAScreen) } }

    /// A persistent WebKit profile's cookie store (`cookies.restore`): the
    /// built-in profile, one the profile book still holds, or the store of
    /// an open tab of the profile; never a private one.
    func cookieStore(profile: BrowserProfileID) -> WKHTTPCookieStore? {
        guard let services else { return nil }
        let profileStore = services.cache.webKit.profileStore
        guard !profileStore.isOffTheRecord(profile) else { return nil }
        let book = services.browserProfiles.book
        if profile == .default || book.profiles.contains(where: { book.engineProfile(for: $0.id) == profile }) {
            return profileStore.dataStore(for: profile).httpCookieStore
        }
        return automationTabs(all: true).map(\.tab).first {
            $0.profileID == profile && $0.webView.configuration.websiteDataStore.isPersistent
        }?.webView.configuration.websiteDataStore.httpCookieStore
    }

    /// Tabs belong to the person's layout: the provider never closes one.
    func closeAutomationTab(_ id: BrowserTabID) {}

    /// The one exception: a browser session's end closes the tabs it created and did not keep
    /// (the host filters out kept, person-driven and paused tabs). It is a normal store close
    /// (`close-tabs`), marked `session_end` so Reopen Closed leaves it out; an older daemon
    /// without `close-reason-v1` keeps the tab (never an unmarked close). The host decides which
    /// tabs a session created and that no person holds (gap: the store does not check it).
    func endSessionTab(_ id: String) async -> Bool {
        guard let services, let tab = announceable(id)?.model else { return false }
        let daemon = services.daemon
        guard daemon.supports(DaemonCapability.closeReason.rawValue) else { return false }
        let surface = tab.surface
        let cache: TabContentCache = services.cache
        // One store close; the page goes with it, as after a person's close.
        let closed = await daemon.run(CloseTabsRequest.command) { connection in
            _ = try await connection.closeTabs([surface], endTerminals: false, reason: .sessionEnd)
        }
        guard closed else { return false }
        cache.release(id)
        // The store's update can come after the close reply.
        _ = try? await ControlDeadline.shared.run(method: "tabs.close", deadline: .now + .seconds(5)) { @MainActor [weak self] in
            for await gone in ObservationStream({ self?.isListed(id) != true }) where gone { return true } // the host's view: after its `tab.gone`
            return false
        }
        return true
    }

    /// Selecting a tab changes the person's view: not through the provider.
    func activateAutomationTab(_ id: BrowserTabID) {}
}

/// Agent-facing protocol text (driver error message), not shown to a person: not localized.
enum AutomationTabError: LocalizedError {
    /// No daemon browser tabs, or the new tab did not appear.
    case unavailable
    /// No window with a pane to hold the tab (or only an incognito one).
    case noPane
    /// A Chromium session's tab, and Chromium cannot open tabs (why).
    case chromiumUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "the app cannot open a browser tab now"
        case .noPane: "the app has no window with a pane for a new tab"
        case .chromiumUnavailable(let reason): "Chromium cannot open a tab: \(reason)"
        }
    }
}
