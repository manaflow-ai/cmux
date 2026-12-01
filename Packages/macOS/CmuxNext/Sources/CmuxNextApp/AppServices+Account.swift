import AppKit
import CmuxNextAccount
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextMacScreen
import CmuxNextMobile
import CmuxNextMobileHost
import CmuxNextPhone
import CmuxNextSettings
import Foundation

extension AppServices {
    /// The daemon handlers command: while an action runs, the machine that
    /// owns its explicit target (`ActionRouting`); otherwise the active
    /// window's machine (the local daemon, or an SSH machine).
    var activeDaemon: DaemonService {
        if let routedDaemon { return routedDaemon }
        guard let machine = windows.active?.state.machineID else { return daemon }
        // A window of a machine turned off by policy (DisabledFeatures) keeps
        // its blocked daemon: commands fail there, never land on this Mac.
        return machines.daemon(machine: machine) ?? machines.anyDaemon(machine: machine) ?? daemon
    }

    /// Publishes `signedIn` / `signedOut` to the action registry.
    func cloudContextDidChange() {
        var context = registry.context
        let signedIn = account.isSignedIn
        context.remove([.signedIn, .signedOut, .cloudWorkspace])
        context.insert(signedIn ? .signedIn : .signedOut)
        if registry.context != context { registry.context = context }
    }

    /// Starts the account (sign-in restore, this Mac's install), wires the iPhone host, and keeps the
    /// registry context current.
    func startAccount() -> Task<Void, Never> {
        account.start(localStore: machines.local.store)
        iphone.pairedQuitRecord = agentPaneStateLoss
        iphone.wire(auth: account.auth, daemon: daemon,
                    agentTabHost: { [weak self] in self?.agentTabs.localHost },
                    surfaceHosts: phoneSurfaceHosts(),
                    siteData: { @MainActor [weak self] request in
                        guard let self else { throw CancellationError() }
                        return try await MobileSiteDataExporter(model: self.locateTab(surface: SurfaceID(rawValue: request.surface)),
                            currentModel: { self.locateTab(surface: SurfaceID(rawValue: request.surface)) },
                            page: { self.cache.existingBrowser($0.id)?.tab }, identity: { $0 },
                            snapshot: { model, page in .init(profileID: BrowserProfileRecord.wireID(for: page.profileID),
                                incognito: self.cache.browserTabs.isIncognitoTab(model.id) || self.cache.cef.stores.offTheRecord.isOffTheRecord(page.profileID),
                                agentsProfile: BrowserProfileRecord.wireID(for: page.profileID) == AgentBrowserProfile.id,
                                url: page.state.url?.absoluteString, navigation: page.state.activeNavigation?.rawValue, isLoading: page.state.isLoading) },
                            readCookies: { try await $0.cookies() },
                            evaluate: { try await $0.evaluate($1, world: $2, gesture: $3) }).read(request)
                    },
                    settings: { [weak self] in self?.settings },
                    bundleID: environment.launch.bundleID, computerName: { await MacName().computerName() })
        iphone.pairWindow = { [weak self] in self?.windows.active?.window }
        iphone.pairNotices = IPhonePairNotices(post: { [weak self] in self?.notifications.desktop.post(id: IPhonePairNotices.id, title: $0,
            body: $1, surface: nil, workspace: nil, defaultSound: true, category: IPhonePairNotices.category) },
            withdraw: { [weak self] in self?.notifications.desktop.withdraw([IPhonePairNotices.id]) })
        // A sign-out starts: the person's own sign-out forgets the paired phones.
        account.willSignOut.append { [weak self] in self?.iphone.signOutStarted() }
        let account = account
        return Task { [weak self] in
            var current: (user: String, team: String)?
            for await state in ObservationStream({ (account.isSignedIn, account.auth.user?.id, account.auth.teamID) }) {
                guard let self else { return }
                self.cloudContextDidChange()
                // A switch of the active team reloads the team's accounts.
                let now = state.0 ? state.1.flatMap { user in state.2.map { (user: user, team: $0) } } : nil
                guard now?.user != current?.user || now?.team != current?.team else { continue }
                if let before = current, before.user == now?.user { self.accounts.model.refresh() }
                current = now
            }
        }
    }

    /// What hostd's `surface` service streams: phone tabs `s<surface>` as streamed simulators (``SimulatorSurfaceSources``,
    /// when SimulatorKit loads) and this Mac's displays `d~<display>` while Share This Mac is on (``MacDisplaySurfaceSources``, view only).
    func phoneSurfaceHosts() -> any MobileHostSurfaceHosting {
        let phoneTabs = SimulatorSurfaceSources.available(phones) ? SimulatorSurfaceSources(phones: phones) { [weak self] raw in
            guard let self, let tab = self.daemon.store.tab(surface: SurfaceID(rawValue: raw)),
                  tab.page == InternalPageID.phone.rawValue else { return nil }
            let route = self.pages.storeKey(of: tab.id).flatMap { (self.pages.provider(.phone) as? PhonePageTab)?.route(for: $0) }
            return .some((route ?? tab.pageRoute).flatMap { PhoneDeviceID($0) })
        } : nil
        let sources = PhoneSurfaceSources(phoneTabs: phoneTabs, macDisplays: MacDisplayCapture.surfaceSources { [weak self] in self?.macScreenPages.hubHost.isSharing ?? false })
        return MobileHostSurfaceClosures(start: { try await sources.start(tab: $0, onExit: $1) }, stop: { await sources.stop(tab: $0) },
                                         stopAll: { await sources.stopAll() }, streamsSimulators: phoneTabs != nil, streamsMacDisplays: true)
    }
}
