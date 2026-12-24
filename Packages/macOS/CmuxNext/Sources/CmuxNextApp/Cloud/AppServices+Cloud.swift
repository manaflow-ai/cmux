import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentCursor
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDesign
public import CmuxNextHomeEngine
import CmuxNextHostedChief
import CmuxNextMacScreen
import CmuxNextMobile
import CmuxNextMobileHost
import CmuxNextPhone
import CmuxNextRemoteView
import CmuxNextRemoteBrowser
import CmuxNextSettings
import Foundation
import QuartzCore

extension AppServices {
    /// The daemon handlers command: while an action runs, the machine that
    /// owns its explicit target (`ActionRouting`); otherwise the active
    /// window's machine.
    var activeDaemon: DaemonService {
        if let routedDaemon { return routedDaemon }
        guard let machine = windows.active?.state.machineID else { return daemon }
        return machines.daemon(machine: machine) ?? machines.anyDaemon(machine: machine) ?? daemon
    }

    /// Publishes `signedIn` / `signedOut` to the action registry.
    func cloudContextDidChange() {
        var context = registry.context
        let signedIn = cloud.isSignedIn
        context.remove([.signedIn, .signedOut, .cloudWorkspace])
        context.insert(signedIn ? .signedIn : .signedOut)
        if registry.context != context { registry.context = context }
    }

    /// Starts Cloud and keeps the registry context current.
    func startCloud() -> Task<Void, Never> {
        cloud.planObserved = { [weak self] in self?.paidPlanObserved($0) }
        cloud.start()
        iphone.pairedQuitRecord = agentPaneStateLoss
        iphone.wire(auth: cloud.auth, daemon: daemon, acpmuxHost: { [weak self] in self?.agentTabs.host }, acpmuxEnvironment: QuitAgents.environment(self),
                    agentTabHost: { [weak self] in self?.agentTabs.localHost },
                    newChatPicks: { [weak self] in NewChatPicks(memory: self?.newTabChoices) },
                    chief: { [weak self] in if let owner = self?.home.chief { IPhoneHostService.ChiefPlacement(session: owner.home.session, socket: await owner.socketPath()) } else { nil } }, chiefConnection: { [weak self] in self?.home.chief.connection.map(ObjectIdentifier.init) },
                    browserHosts: IPhoneBrowserHosts.make, surfaceHosts: phoneSurfaceHosts(),
                    cloudLinks: { [weak self] in await self?.phoneCloudLinks() ?? MobileHostCloudLinks() },
                    siteData: { @MainActor [weak self] in try await MobileSiteDataExporter.read($0, in: self) },
                    settings: { [weak self] in self?.settings },
                    bundleID: environment.launch.bundleID, computerName: { await MacName().computerName() })
        iphone.pairWindow = { [weak self] in self?.windows.active?.window }
        iphone.pairNotices = IPhonePairNotices(post: { [weak self] in self?.notifications.desktop.post(id: IPhonePairNotices.id, title: $0,
            body: $1, surface: nil, workspace: nil, defaultSound: true, category: IPhonePairNotices.category) },
            withdraw: { [weak self] in self?.notifications.desktop.withdraw([IPhonePairNotices.id]) })
        cloud.willSignOut.append { [weak self] in self?.githubAppLease.signOutStarted(); self?.iphone.signOutStarted() }
        let cloud = cloud
        return Task { [weak self] in
            var account: (user: String, team: String)?
            var leaseAccount = GitHubAppLease.Account()
            for await state in ObservationStream({ (cloud.isSignedIn, cloud.auth.user?.id, cloud.auth.teamID, cloud.auth.managedTeamID != nil) }) {
                guard let self else { return }
                self.cloudContextDidChange()
                let user = state.0 ? state.1 : nil
                let team = GitHubAppLease.backendTeam(stackProjectID: cloud.auth.configuration.stackProjectID,
                                                      userID: user, stackTeamID: state.2, managed: state.3)
                if leaseAccount.changed(user: user, team: team) {
                    let project = cloud.auth.configuration.stackProjectID
                    self.githubAppLease.accountChanged(user: user.map { CloudIdentity.workerUserID(stackProjectID: project, stackUserID: $0) },
                                                       team: team)
                }
                let current = state.0 ? state.1.flatMap { user in state.2.map { (user: user, team: $0) } } : nil
                guard current?.user != account?.user || current?.team != account?.team else { continue }
                if let before = account, before.user == current?.user { self.accounts.model.refresh() }
                account = current
            }
        }
    }
}

extension AppServices {
    func phoneSurfaceHosts() -> any MobileHostSurfaceHosting {
        let phoneTabs = SimulatorSurfaceSources.available(phones) ? SimulatorSurfaceSources(phones: phones) { [weak self] raw in
            guard let self, let tab = self.daemon.store.tab(surface: SurfaceID(rawValue: raw)),
                  tab.page == InternalPageID.phone.rawValue else { return nil }
            let route = self.pages.storeKey(of: tab.id).flatMap { (self.pages.provider(.phone) as? PhonePageTab)?.route(for: $0) }
            return .some((route ?? tab.pageRoute).flatMap { PhoneDeviceID($0) })
        } : nil
        return MobileHostSurfaceClosures(start: { tab, onExit in
            guard let phoneTabs else { throw SimulatorSurfaceSources.Failure.notPhoneTab }
            return try await phoneTabs.start(tab: tab, onExit: onExit)
        }, stop: { tab in await phoneTabs?.stop(tab: tab) }, stopAll: { await phoneTabs?.stopAll() }, streamsSimulators: phoneTabs != nil)
    }

    func phoneCloudLinks() async -> MobileHostCloudLinks {
        guard cloud.auth.isSignedIn, cloud.auth.user?.id != nil else { return MobileHostCloudLinks() }
        return MobileHostCloudLinks(paid: machines.cloudLimits?.paysForCloud ?? false, desktops: false, links: [])
    }
}

// Hosted Chief computer take-over control source and shared pointer painter.
extension AppServices {
    @MainActor
    func chiefComputerControlSource(agent: String?, machine: String?) -> HomeChiefComputerControlSource? {
        if let agent, ChiefComputerControlClient.isAgentID(agent) {
            return .sandbox(agent: agent, store: cloud.computerControl, client: ChiefComputerControlClient(send: home.hostedChief.brainRoute))
        }
        return nil
    }

    @MainActor
    func chiefComputerPointerPainter(chief: @escaping () -> String) -> (CALayer) -> (CGPoint?) -> Void {
        { layer in
            let track = AgentCursorPointerTrack(host: AgentCursorLayerHost(hostLayer: layer, label: { _ in chief() }, motion: AgentCursorWiring.motionPolicy),
                                                session: "chief-computer")
            return { track.show($0, in: layer.bounds) }
        }
    }
}

extension RemoteDesktopWatchFeed: HomeChiefComputerLiveFeed {}

extension MobileSiteDataExporter {
    static func read(_ request: MobileHostSiteDataRequest, in app: AppServices?) async throws -> MobileHostSiteData {
        guard let app else { throw CancellationError() }
        let surface = SurfaceID(rawValue: request.surface), cache = app.cache
        return try await MobileSiteDataExporter(model: app.locateTab(surface: surface), currentModel: { app.locateTab(surface: surface) },
            page: { cache.existingBrowser($0.id)?.tab }, identity: { $0 }, snapshot: { model, page in .init(profileID: BrowserProfileRecord.wireID(for: page.profileID),
                incognito: cache.browserTabs.isIncognitoTab(model.id) || cache.cef.stores.offTheRecord.isOffTheRecord(page.profileID),
                agentsProfile: BrowserProfileRecord.wireID(for: page.profileID) == AgentBrowserProfile.id,
                url: page.state.url?.absoluteString, navigation: page.state.activeNavigation?.rawValue, isLoading: page.state.isLoading, commits: page.state.commits) },
            readCookies: { try await $0.cookies() }, evaluate: { try await $0.evaluate($1, world: $2, gesture: $3) }).read(request)
    }
}

extension AppServices: StudioHost {
    var workspaceDeviceEnabled: Bool { !machines.isFeatureDisabled(.cloud) }
    var canWarmWorkspace: Bool {
        guard let active = windows.active, !windows.isIncognito(window: active.state.id) else { return false }
        return active.content != nil && memoryPressure.allowsWarming()
    }

    private var devicePane: PaneController? {
        guard let pane = windows.active?.focusedPane, machines.studio(pane.daemon) != nil else { return nil }
        return pane
    }
    var focusedDevicePane: String? { devicePane?.paneKey }
    var focusedDeviceTab: String? { devicePane?.selectedTab?.id }

    func deviceWindow(_ id: String?) -> StudioWindow? {
        guard let target = id.flatMap(windows.controller(for:)) ?? windows.active else { return nil }
        let state = target.state
        return StudioWindow(id: state.id, workspace: state.workspaceID, incognito: windows.isIncognito(window: state.id),
                            local: state.machineID == daemon.machineID, cloud: state.machineID == machines.studio?.machineID)
    }

    func deviceWindowID(for workspace: String) -> String? { windows.actingWindow(for: workspace) ?? windows.active?.state.id }
    func deviceLocalWorkspace() { windows.newWorkspace(in: windows.active?.state, on: daemon) }
    func refuseDeviceAction(_ message: String) { registry.refuse(message) }
    func releaseDeviceTerminal(_ key: String) { cache.release(key) }

    func stopRemoteServices() {
        machines.studio?.stop()
        ssh.stop()
        serverReach.stop()
    }
}
