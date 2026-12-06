import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextComputerUse
import CmuxNextControl
import CmuxNextDaemonService
import CmuxNextDaemon
import CmuxNextDevices
import CmuxNextIcons
import CmuxNextMacScreen
import CmuxNextServer
import CmuxNextSettings
import Foundation

extension InternalPageID {
    /// Mac Screen: one of the user's devices' screens, or the home page (the
    /// user's devices, Allow Mac Screen on This Mac). Its own tab kind, not a browser page.
    nonisolated static let macScreen = InternalPageID(rawValue: "mac-screen")
}

extension MacScreenTabView: InternalPageFocusing {}

/// Mac Screen page tabs: the app's side (where tabs open, close and retitle);
/// `MacScreenPages` owns each tab's screen. A tab's route is its record
/// ("home" or "device:<device id>", never a secret), so a relaunched or
/// reopened tab shows it again, behind the Connect card.
final class MacScreenPageService: InternalPageProvider {
    /// Weak: AppServices owns this service (a lazy property), never the other way round.
    private weak var services: AppServices?
    /// The tabs' screens; AppServices made them before this service.
    private let pages: MacScreenPages
    /// Browser tabs on a Mac Screen address already being replaced.
    private var replacing: Set<String> = []

    init(services: AppServices) {
        self.services = services
        pages = services.macScreenPages
        var events = MacScreenTabEvents()
        events.titleChanged = { [weak self] key in
            guard let pane = self?.services?.paneController(showingTab: key) else { return }
            pane.apply(pane.snapshot())
        }
        events.openInNewTab = { [weak self] record, key in
            guard let self, let services = self.services,
                  let pane = services.paneController(showingTab: key) ?? services.windows.active?.focusedPane else { return }
            open(record, in: pane, focus: true, byPerson: true)
        }
        events.closeTab = { [weak self] key in self?.close(key) }
        events.routeTitlesChanged = { [weak self] in
            // Unopened restored tabs take their device names (read from disk or the hub).
            for controller in self?.services?.windows.controllers ?? [] {
                for pane in controller.content?.panes.values.map({ $0 }) ?? [] { pane.apply(pane.snapshot()) }
            }
        }
        events.replaceTab = { [weak self] record, key in self?.replace(key, with: record) ?? false }
        // Sign In on a Mac Screen card or the home page: the app's one cmux sign-in (msg 3790).
        events.signIn = { [weak self] in
            guard let services = self?.services else { return }
            CmuxSignInOffer(registry: services.registry, isSignedIn: { services.cloud.isSignedIn }).signIn()
        }
        events.openTerminal = { [weak self] target, command in
            guard let services = self?.services else { return }; let machines = services.machines
            Task { await ViewedMachineTerminal(app: (machines.cloud.map(\.machineID) + machines.ssh.map(\.machineID) + machines.servers.map(\.machineID)).map { (id: $0, name: machines.machineName($0)) }, joined: services.joinedMachines.machines, joinedByMachine: services.serverReach.signedIn.joinedByMachine, window: services.windows.active?.window, registry: services.registry) { MachineRowActions.signedInDial(services, newWorkspace: $0) }.open(name: target.name, machineID: target.machineID, command: command) } // task-owner: one open (More › Open Terminal), ends with its answer
        }
        events.openGrant = { [weak self] daemonId, deviceId, grant in
            Task { await self?.openGrant(daemonId: daemonId, deviceId: deviceId, grant: grant) } // task-owner: one permission-pane request
        }
        events.storeTabID = { [weak self] key in
            guard let self, let services = self.services, let pane = services.paneController(showingTab: key),
                  let id = services.pages.stripID(showing: key, in: pane), id.rawValue != key else { return nil }
            return id.rawValue
        }
        pages.events = events
    }

    private func openGrant(daemonId: String, deviceId: String, grant: HubScreenShare.Grant) async {
        guard let services else { return }
        let failure = L.t("macScreen.home.openGrantFailed", "Couldn’t open the screen sharing permissions on this device.")
        guard let environment = QuitAgents.environment(services),
              let line = await AcpmuxPersonLine.open(environment, deadline: .seconds(30)) else {
            services.registry.refuse(failure)
            return
        }
        defer { line.close() }
        guard line.isPerson else {
            services.registry.refuse(failure)
            return
        }
        let result = await line.call("_acpmux/screen_share_open_grant",
                                     ["daemonId": daemonId, "deviceId": deviceId, "grant": grant.rawValue])
        if result?["ok"] as? Bool != true {
            services.registry.refuse(result?["error"] as? String ?? line.lastError ?? failure)
        }
    }

    /// Closes the Mac Screen tab `key` like the tab's own close. `replaced`:
    /// another tab took its place (Connect on the home page), so no
    /// “Closed” undo toast offers it back.
    private func close(_ key: String, replaced: Bool = false) {
        guard let services, let pane = services.paneController(showingTab: key), let id = services.pages.stripID(showing: key, in: pane) else { return }
        services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id.rawValue),
                                                                          origin: replaced ? .script : .user))
    }

    /// A person asked tab `key` to show `record` (the home page's Connect,
    /// a screen's Home): `record` opens as a new tab right after `key`,
    /// selected and confirmed, and `key` closes once the new tab exists (a
    /// store tab once the daemon made it, so a pane whose only tab was `key`
    /// never empties and closes). The new tab's route names `record`, so a
    /// relaunch shows the same Mac. False when no pane lists `key`.
    private func replace(_ key: String, with record: MacScreenRecord) -> Bool {
        guard let services, let pane = services.paneController(showingTab: key), let id = services.pages.stripID(showing: key, in: pane) else { return false }
        // The new tab goes after the selected one: this one.
        if pane.stripModel.selectedID != id { pane.select(id) }
        open(record, in: pane, focus: true, byPerson: true) { [weak self] in self?.close(key, replaced: true) }
        return true
    }

    var page: InternalPageID { .macScreen }
    var title: String { MacScreenPages.homeTitle }
    var symbol: String { "display" }
    var icon: IconName? { .remoteDisplay }

    func title(for key: String) -> String { pages.title(for: key) }
    func makeView(for key: String, in window: WindowController?) -> NSView { pages.makeView(for: key) }
    func tabClosed(_ key: String) { pages.tabClosed(key) }
    func route(for key: String) -> String? { pages.route(for: key) }
    func restore(_ route: String, for key: String) { pages.restore(route, for: key) }
    func title(forRoute route: String) -> String? { pages.title(forRoute: route) }

    /// Opens a Mac Screen tab showing `record` after `pane`'s selected tab: a
    /// store tab where the pane's daemon holds page tabs, else an app-only
    /// one. `focus` selects and focuses it; `byPerson`: a person asked for it
    /// here, so a Mac's screen connects without asking. `created` runs once
    /// the tab exists (a store tab: once the daemon made it).
    @discardableResult
    func open(_ record: MacScreenRecord, in pane: PaneController, focus: Bool, byPerson: Bool,
              created: (@MainActor () -> Void)? = nil) -> String {
        let key = LocalPageTab.makeKey(.macScreen)
        pages.prepareOpen(key, record: record, byPerson: byPerson)
        guard let services else { return key }
        let window = services.windowController(showing: pane)
        if focus { window?.leaveTopPage() }  // under Home a focused tab opened unseen (feature-flows walk 11-27 04:04Z: Home read, no macScreen.home)
        let made = pages.whenCreated(key, focus: focus, then: created)
        let onCreated: (@MainActor (SurfaceID) -> Void)? = if let made { { (_: SurfaceID) in made() } } else { nil }
        if let window, services.pages.openStoreTab(.macScreen, in: pane, window: window, focus: focus, key: key, created: onCreated) != nil {
            return key
        }
        services.pages.open(.macScreen, in: pane.paneKey, of: pane.daemon.store, after: pane.stripModel.selectedID?.rawValue, window: window, key: key)
        pane.apply(pane.snapshot())
        if focus { services.pages.reveal(key, in: pane) }
        made?()
        return key
    }

    /// Opens `record`'s tab unselected in `model`, a pane no window shows: nothing is selected, focused or raised,
    /// and the screen connects unseen, so an agent's probe needs no idle person (as `file.open` into a parked pane).
    func open(_ record: MacScreenRecord, parkedIn model: PaneModel, byPerson: Bool) {
        let key = LocalPageTab.makeKey(.macScreen)
        pages.prepareOpen(key, record: record, byPerson: byPerson)
        guard let services else { return }
        let made = pages.whenCreated(key, focus: false, then: nil), daemon = services.daemon(for: model)
        if let window = services.windows.active ?? services.windows.controllersActingFirst.first,
           services.pages.openStoreTab(.macScreen, in: model, of: daemon, services: services, controller: nil, window: window,
                                       focus: false, key: key, created: { _ in made?() }) != nil { return }
        services.pages.open(.macScreen, in: model.id, of: daemon.store, key: key)
        made?()
    }

    /// A Mac Screen address (`cmux://mac-screen…`) typed in a browser's
    /// address bar or opened as a browser tab: its tab opens in `pane`, else
    /// the active window's focused pane. Only a person's input connects at once.
    func openAddress(_ record: MacScreenRecord, in pane: PaneController?, focus: Bool) {
        guard let pane = pane ?? services?.windows.active?.focusedPane else { return }
        open(record, in: pane, focus: focus, byPerson: RemoteViewPageService.isPersonInput(ActionRunScope.current))
    }

    /// A browser tab whose record is a Mac Screen address (made before Mac
    /// Screen had its own tab kind): the Mac Screen tab opens beside it,
    /// waiting for Connect, and the browser tab closes. Once per tab.
    func replaceBrowserTab(_ key: String, url: URL) {
        guard replacing.insert(key).inserted else { return }
        let record = MacScreenRecord(url: url) ?? MacScreenRecord(macID: nil)
        // task-owner: one replacement after the snapshot that listed the tab is applied
        Task { @MainActor [weak self] in
            guard let self, let services else { return }
            if let pane = services.paneController(listing: key) {
                open(record, in: pane, focus: pane.stripModel.selectedID?.rawValue == key, byPerson: false)
            }
            services.cache.pageRequests.closeTab(key)
        }
    }
}

extension AppServices {
    static func makeMacScreenPages(_ services: AppServices) -> MacScreenPages {
        let pages = MacScreenPages(store: .forApplication(bundleIdentifier: services.environment.launch.bundleID, loginKeychain: services.loginKeychain), work: services.work, sessionReports: .init { [reporter = services.crashReporting.reporter] in reporter.reportScreenShareSession(json: $0) })
        pages.useActions(of: services.registry, isPersonEvent: services.personInput.isPerson)
        // SECURITY: a joined Mac serves only what its person allowed here (with the model gone, nothing),
        // and a session stops once that no longer allows it.
        let consent = services.joinConsent
        pages.hubHost.consentGate = { [weak consent] ticket in await consent?.macScreenGate(ticket) ?? false }
        consent.changed = { [weak consent, weak host = pages.hubHost] in
            host?.consentChanged { consent?.macScreenPermits($0) ?? false }
        }
        pages.deviceSetup.runner = MacScreenDeviceSetup.runner(daemon: services.daemon)
        return pages
    }

    /// The device hub follows the cmux account (CloudAuth).
    static func makeDeviceHub(_ services: AppServices) -> DeviceHubService {
        DeviceHubService(pages: services.macScreenPages, auth: services.cloud.auth, configuration: services.cloud.configuration,
                         bundleIdentifier: services.environment.launch.bundleID, loginKeychain: services.loginKeychain)
    }

    /// Mac Screen follows its settings (Send System Shortcuts; DEV: Relay Only).
    func followMacScreenSettings(_ settings: SettingsController) {
        macScreenPages.follow(settings) { [weak self] in self?.registry.refuse($0) }
    }

    /// Screen Sharing (`macScreen.open`): the home page beside the dock of the pane the action ran on, else of the active window's focused pane, the window off its top page by `open` (opened in Home's dock it never showed, walk 45927048373); where Home stands for the hidden home workspace, in a workspace the window shows, as from another app (a tab there was never drawn, walk on NIGHTLY 946de8ba).
    func openMacScreen(for device: String = "", in target: PaneController?) {
        if let window = target.flatMap({ windowController(showing: $0) }) ?? windows.active, !window.holdsVisiblePageTab { return externalOpen.perform(.macScreen(device: device)) }
        guard let pane = (target ?? windows.active?.focusedPane).map({ windowController(showing: $0)?.content?.pageTabPane(from: $0) ?? $0 }) else { return registry.refuse(RefusalStrings.noWindowOpen) }
        macScreenTabs.open(macScreenPages.record(forDevice: device, requesting: .view), in: pane, focus: true, byPerson: true)
    }

    /// The pane whose strip lists tab `key` (any kind of tab).
    func paneController(listing key: String) -> PaneController? {
        windows.controllers.lazy.compactMap { $0.content?.panes.values.first { $0.tab(StripTabID(key)) != nil } }.first
    }

    func registerMacScreenDebug(on router: ControlRouter?) {
        macScreenPages.registerControl(on: router) { [weak self] record, key in self.map { $0.openDebugMacScreen(record, pane: key, byPerson: false) } ?? "no pane" }
    }

    var cmuxRemoteActions: CmuxRemoteActionEnvironment {
        CmuxRemoteActionEnvironment(remote: cmuxRemote, screenHost: macScreenPages.hubHost, hub: { [weak self] in self?.macScreenPages.hub }, window: { [weak self] in self?.windows.active?.window },
                                    openDevices: { [weak self] in try? self?.settingsWindow.show(section: nil, route: "devices") }, shareConsent: .setting({ [weak self] in self?.settings },
                                    ownJoin: CmuxRemoteOwnJoin(last: { [weak self] in self?.joinConsent.ownsJoin(self?.cloud.auth) ?? false }, now: { [weak self] in await self?.joinConsent.readOwnJoin(self?.cloud.auth) ?? false })))
    }

    /// cmux Remote (docs/cmux-remote.md): the daemon's signed host for Computer Use and Screen
    /// Sharing; ``CmuxRemoteService`` does the work, this only passes it the app's parts.
    func startCmuxRemote(_ settings: SettingsController) {
        // Every build (Release and NIGHTLY embed no cmux Remote: the daemon's own worker sends these). The menu bar
        // icon's dot while an agent acts and an open menu's rows; each driven window live in its agent's own pane.
        cmuxRemote.followComputerUseActivity(daemon.store) { [weak self] acting in
            self?.menuBarExtra.computerUseActive = acting
            self?.menuBarExtra.computerUseSessionsChanged()
        }
        computerUsePreviews.follow(daemon.store)
        let auth = cloud.auth
        guard let devices = cmuxRemote.start(bundleID: environment.launch.bundleID ?? "com.cmuxterm.app.next", loginKeychain: loginKeychain, deviceHub: deviceHub, pages: macScreenPages,
                                             tokens: { try await auth.tokens().access }) else { return }
        let consent = joinConsent, previous = consent.changed
        let syncConsent = cmuxRemote.bindConsent(devices) { [weak consent] in
            guard let consent else { return (true, false, false) }
            return (consent.enabled, consent.permitsMacScreen(control: false), consent.permitsMacScreen(control: true))
        }
        consent.changed = {
            previous()
            syncConsent()
        }
        cmuxRemote.follow(settings) { [weak self] in
            guard let self else { return (false, false) }
            _ = daemon.identity?.capabilities.count // a reconnected daemon sends the switches again
            return (cloud.isSignedIn, !registry.disabledFeatures.contains(.computerUse))
        }
        // The person's Computer Use policy and the cursor's animation switches go to cmux Remote's
        // worker, from the first settings load on (``CmuxRemoteService/followComputerUse(_:)`` waits for it).
        cmuxRemote.followComputerUse { [weak self, weak settings] in
            guard let self, let settings else { return nil }
            _ = daemon.identity?.capabilities.count // a reconnected daemon gets the policy again
            return CmuxRemoteComputerUsePolicy(settings: settings.snapshot)
        }
    }

    /// The device hub follows the hub address (`deviceHub.url` in DEV builds) and the cmux account.
    func startDeviceHub(_ settings: SettingsController) {
        // cmux Remote (its hub is made with its device identity), then the acpmux daemon's share host, which owns this Mac's device.
        startCmuxRemote(settings)
        ShareHostDevice.prefer(in: deviceHub, build: environment.build, bundleID: environment.launch.bundleID, loginKeychain: loginKeychain) { [auth = cloud.auth] in try await auth.tokens().access }
        deviceHub.start(settings: settings, deviceKind: { [weak daemon = self.daemon] in daemon?.identity?.machineDevice })
        cloud.willSignOut.append { [weak self] in self?.deviceHub.willSignOut() }
    }

    /// `debug.device_hub` (DEV builds).
    func registerDeviceHubDebug(on router: ControlRouter?) {
        macScreenPages.registerDeviceHubDebug(on: router, settings: deviceHub.settingsModel) { [weak self] record, key in
            self.map { $0.openDebugMacScreen(record, pane: key, byPerson: true) } ?? "no pane"
        }
    }

    /// A debug method's Mac Screen tab: in the pane named `key`, else the active or first window's focused pane.
    private func openDebugMacScreen(_ record: MacScreenRecord, pane key: String?, byPerson: Bool) -> String? {
        let named = key.flatMap { key in windows.controllers.lazy.compactMap { $0.content?.panes.values.first { $0.paneKey == key } }.first }
        guard let pane = named ?? windows.active?.focusedPane ?? windows.controllers.first?.focusedPane else { return "no pane" }
        macScreenTabs.open(record, in: pane, focus: true, byPerson: byPerson)
        return nil
    }
}
