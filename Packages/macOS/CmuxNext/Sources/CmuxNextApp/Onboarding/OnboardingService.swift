import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentCursor
import CmuxNextAgentIntegrations
import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextBrowser
import CmuxNextBrowserImport
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextCookieImport
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextHome
import CmuxNextHomeModel
import CmuxNextImportCards
import CmuxNextOnboarding
import CmuxNextPages
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextUpdater
import os

/// Owns the tool window (Import from Browser, Computer Use setup), the
/// browser-data import offer, the default-app registry and the imported
/// data, and feeds imported history to the omnibar at launch. First-run onboarding
/// (windows, Set Up cmux card, history page) is off unless `--onboarding`
/// (``AppEnvironment/launchSteps``): launches go straight to the main window. The one-time classic migration adds classic's workspaces
/// to the restored windows (classic-migration-DESIGN.md).
@MainActor
final class OnboardingService {
    unowned let services: AppServices
    let defaultApps: any DefaultAppRegistering
    let importStore: ImportedDataStore
    /// The one tool window (set up in `init`).
    private let presenter: OnboardingWindowPresenter
    var controller: OnboardingWindowController? { presenter.controller }
    private(set) var immersiveController: ImmersiveOnboardingController?
    let setupNotice: WorkStyleNotice
    private let setupModal = SetupModalPresenter()
    var setupModalController: SetupModalController? { setupModal.controller }
    private var immersiveHost: ImmersiveOnboardingHostImpl?; private var immersivePostRestoreTask: Task<Void, Never>?
    private var immersiveFlagsUnsubscribe: (@MainActor () -> Void)?
    /// The tour can finish before the first workspace restores. Only the outro leads to setup.
    private var firstTourCompleted: Bool?
    var immersiveFinishedThisLaunch: Bool { firstTourCompleted != nil }
    /// Waiters paused until the active immersive onboarding finishes (`untilImmersiveOnboardingFinished()`).
    private var immersiveFinishWaiters: [CheckedContinuation<Void, Never>] = []
    /// The empty launch workspace created by `WindowManager.restore()`, if any, so an in-onboarding classic
    /// import can replace it cleanly just as `migrateClassicAtLaunch` does.
    var launchFirstWorkspaceID: String?
    /// UserDefaults for `FirstLaunchOnboarding` (injectable for tests; defaults to `.standard`).
    var firstLaunchDefaults: UserDefaults = .standard
    let opticalScalerRegistry = OpticalScalerRegistry()
    weak var immersivePinnedController: WindowController?; var immersiveDedicatedWindowID: String?; var immersiveDedicatedSpaceID: ProfileID?; weak var immersivePreviousUserWindow: NSWindow?
    var immersiveCursorDemo = AgentCursorDemo()
    /// The browser-data import offer on the first browser tab of a launch.
    private(set) lazy var browserImportOffer = BrowserImportOfferService(services: services)
    /// Background-discovered local folders offered by new agent tabs.
    private var classicProjectFolders = ClassicProjectFolders()
    var projectFolders: [String] { classicProjectFolders.folders }
    var classicFolderDefaults: UserDefaults? { get { classicProjectFolders.defaults } set { classicProjectFolders.defaults = newValue } }
    private var projectScanTask: Task<Void, Never>?
    /// Follows `browser.import.enabled` (``BrowserImportGate``).
    private var importSettingFollow: Task<Void, Never>?; private var cookieBannerFollow: Task<Void, Never>?
    // Made on first use, not a `lazy var`: the Linux Swift 6.3.3 compile (warm DEV slots, the Linux build pool) rejects the
    // lazy initializer ("default argument cannot be both main actor-isolated and actor-isolated").
    private var madeCookieSyncGate: OnboardingCookieSyncGate?
    var cookieSyncGate: OnboardingCookieSyncGate {
        if let gate = madeCookieSyncGate { return gate }
        let gate = OnboardingCookieSyncGate(heldForImmersive: services.environment.immersiveOnboarding || services.environment.setupModalOnboarding) { [weak self] in await self?.historySync.cookies?.setPaused($0) }
        madeCookieSyncGate = gate
        return gate
    }

    /// How `workspace.importClassic` reaches a classic SSH workspace's host:
    /// the daemon for that destination. Nil connects through `SSHService`
    /// (tests stand in a daemon).
    var classicSSH: (@MainActor (String) throws -> DaemonService)?
    /// The toast `workspace.importClassic` or the launch migration showed last.
    var classicImportNotice: String?
    var classicSessionsDirectory: URL?  // Where a failed launch import looks for classic's saved session; nil: this build's.
    /// Whether launch runs the classic migration; nil decides by build (shipping builds only).
    var classicMigrationAtLaunch: Bool?
    /// Answers the migration preview; nil presents the native cmux dialog.
    /// Tests inject an answer without creating UI.
    var classicMigrationConfirmation: (@MainActor (ClassicImportPreview) async -> ClassicImportAnswer)?
    /// The app installs the import of its settings and palette history alongside the settings controller.
    var importClassicSettings: (@MainActor () async throws -> Void)?
    /// The migration run in flight or last finished: a new run waits for it.
    var classicMigrationRun: Task<ClassicMigrationOutcome, any Error>?
    private var classicRestoreProgressHandle: ClassicRestoreProgressHandle?
    lazy var classicRestoreProgress = ClassicRestoreProgressCoordinator(modal: { [weak self] in self?.setupModalController }, showPanel: { [weak self] progress in if let self, self.classicRestoreProgressHandle == nil { self.classicRestoreProgressHandle = ClassicImportStrings.restoringToast(in: self.services.windows.active?.window, progress: progress) } }, updatePanel: { [weak self] progress in self?.classicRestoreProgressHandle?.update(progress) }, dismissPanel: { [weak self] in self?.classicRestoreProgressHandle?.dismiss(); self?.classicRestoreProgressHandle = nil })

    /// Keep in Sync's watches (imported cookies' too); `start` also seeds each profile's omnibar with its imported pages.
    private(set) lazy var historySync = BrowserFolderAccess().historySync(store: importStore, reader: services.browserDataReader, cookies: ChromiumCookieDestination { [cef = services.cache.cef] in try await cef.importCookies($0, into: $1) },
        stopped: { [weak services] name in if let services { BrowserFileImport.toast(services, id: "cookie-sync-stopped", BrowserImportOfferStrings.syncStopped(name)) } },
        deliver: SavingImportDestination.omnibar(services.cache))

    /// Computer Use Setup: the helper's grants for the palette action, Settings and the tool window.
    private(set) lazy var computerUseSetup = ComputerUseSetup.app(services: services)

    /// The Agents step's sign-ins: Settings > Agents > Harnesses' reader over this Mac's acpmux.
    private(set) lazy var signInHarnesses = SettingsHarnesses(environment: { [weak services] in services.flatMap(QuitAgents.environment) },
        openTerminal: { [weak self] line in await self?.openSignIn(line) ?? false }, openSignInPage: { [weak self] url, hosts in self?.openSignInPage(url, hosts) })
    /// Settings > Agents' cmux Tools card: `agents.cmuxMcp` and `cmux setup mcp`'s report.
    private(set) lazy var agentTools = AgentToolsCLISource(cli: { [bundled = services.bundledCLI] in await bundled.resolve() }, settings: { [weak services] in services?.settings })
    /// Make cmux Yours' choices over the settings owner (each pick one publish; the reload applies density's tokens); unset Opacity reads the window's.
    private(set) lazy var firstRunChoices = FirstRunChoicesSettingsSource(settings: { [weak services] in services?.settings },
        windowOpacity: { [weak services] in (services?.windows.active?.themeScope ?? ThemeScope.app).shownWindowOpacity })
    /// The top page a Sign In left; it shows again once the tool window closes.
    private var pageLeftForSignIn: TopPageRoute?

    init(services: AppServices) {
        self.services = services
        setupNotice = WorkStyleNotice(offered: services.environment.offersWorkStyle)
        presenter = OnboardingWindowPresenter(activeLook: services.activeLook)
        let environment = ProcessInfo.processInfo.environment
        // Test launches never change the Mac's real default browser.
        defaultApps = environment[RecordingDefaultApps.environmentKey] == "1" ? RecordingDefaultApps() : SystemDefaultApps()
        let support = NextSupport.applicationSupportDirectory()
        importStore = ImportedDataStore(directory: support.appending(path: services.environment.launch.bundleID ?? "com.cmuxterm.app.next")
            .appending(path: "BrowserImport", directoryHint: .isDirectory))
        // Keep Cmd-T off the file system hot path. The scan is bounded and runs
        // once in the background while the app is starting.
        projectScanTask = Task { [weak self] in
            let agent = await Task.detached {
                var scan = AgentProjectScan.live()
                scan.filesPerApp = 200
                return scan.run().map(\.id)
            }.value
            guard let self else { return }
            classicProjectFolders.addScanned(agent)
        }
        presenter.makeModel = { [weak self] step in
            self.map { OnboardingModel(services: AppOnboardingServices(owner: $0), step: step, choices: $0.firstRunChoices) }
        }
        presenter.onWindowClose = { [weak self] in if let self, let page = pageLeftForSignIn { pageLeftForSignIn = nil; _ = TopPages.show(page, services: services) } }
    }

    /// Remember local project suggestions from the accepted plan in NEXT's defaults.
    func rememberClassicFolders(in plan: ClassicMigrationPlan) { classicProjectFolders.remember(in: plan) }

    /// Follows `browser.import.enabled` from `settings` (`AppServices.settings`).
    func followImportSetting(_ settings: SettingsController) {
        importSettingFollow?.cancel()
        importSettingFollow = BrowserImportGate(host: services).follow(settings)
        cookieBannerFollow?.cancel()
        cookieBannerFollow = browserImportOffer.followBannerSetting(settings)
    }

    /// `browser.import.enabled` turned off: the browser tab's offer goes and an Import from Browser
    /// window still open closes.
    func importTurnedOff() {
        browserImportOffer.importTurnedOff()
        guard let controller, controller.model.step == .importData else { return }
        controller.close()
    }

    /// Opens the tool window for `step` (or brings the open one forward).
    /// `importKinds` checks only those kinds on the import step and
    /// `importTarget` names the cmux browser profile they go into (the
    /// browser-data offer: into the tab's profile); without kinds the step
    /// makes one profile per source.
    func show(step: OnboardingModel.Step, importKinds: Set<ImportDataKind>? = nil, importTarget: String? = nil) {
        // `browser.import.enabled` off: the import window does not open, whoever asks.
        if step == .importData, !services.browserImportEnabled { return }
        presenter.show(step: step) { model, reused in
            if let importKinds {
                model.importer.preset(kinds: importKinds, into: importTarget)
            } else if reused {
                model.importer.resetTarget()
            }
        }
    }

    /// The guided Computer Use window (`palette.computerUse.setup` and the two Grant actions, which
    /// Settings' Grant Access runs too): every entry opens it, as the earlier app did, never System
    /// Settings by itself. `pane`: a Grant action's grant, whose Allow starts in the window once the
    /// grants are read (System Settings opens with the drag panel docked to it), only on the
    /// person's own run. `byPerson` false (an agent's `cmux action run`): the window comes forward
    /// without the keys, bounces the Dock icon while another app is active, and starts nothing:
    /// Computer Use is never turned on, and System Settings never opens, without the person's Allow.
    /// `inFront`: the run may change the view (the person's run, or one that asked for focus);
    /// otherwise the window opens behind with a Dock bounce. `byPerson`: the person's own gesture
    /// in this app (``ActionInvocation/isPersonsOwnRun``), never an agent's, a page's or a
    /// `focus` request: only that starts the grant's Allow, which can turn Computer Use on.
    func showComputerUse(allowing pane: ComputerUsePermissionPane? = nil, inFront: Bool, byPerson: Bool) {
        computerUseSetup.recheck()
        presenter.show(step: .computerUse, quietly: !inFront) { model, _ in
            if let pane, byPerson { model.computerUse.allowOnceKnown(pane) }
        }
    }

    /// A Sign In's login in a local terminal tab (false: none opened), or its provider's page in the front window beside this tool window, which slides off the page's pane and back once the sign-in ends (``WindowPlacement/sideBySide(_:besidePane:)``). A top page covers either, so it shows once the page is left.
    private func openSignIn(_ line: String) async -> Bool { leaveTopPageForSignIn(); return await services.openLocalProviderLogin(line) }
    private func openSignInPage(_ url: URL, _ hosts: [String]) -> (@MainActor () -> Void)? {
        DefaultBrowserSignIn.open(url) { leaveTopPageForSignIn(); var putBack: @MainActor () -> Void = {}; let back = services.linkOpener.openSignInPage(url, beside: nil, stillOn: hosts) { [weak self] pane in if let tool = self?.controller?.window { putBack = WindowPlacement.sideBySide(tool, besidePane: pane.view) } }; return { back(); putBack() } }
    }
    private func leaveTopPageForSignIn() { if let window = services.windows.active, let page = window.shownTopPage, window.leaveTopPage() { pageLeftForSignIn = pageLeftForSignIn ?? page } }

    /// Home's Set Up cmux card (``FirstRunSetup``): what a first run offers, in place of the first-run windows.
    private(set) lazy var setup = FirstRunSetup(skipsOnboarding: services.environment.launchSteps == .none || services.environment.classicUpgrade)

    /// Meet Chief (``ChiefOnboarding``): a fresh install's first look at Chief, in its chat (no window: no `--onboarding` needed).
    private(set) lazy var chief = ChiefOnboarding(defaults: .standard, settings: HomeChiefOnboardingSettings { [weak services] in services?.settings },
                                                  skipsOnboarding: services.environment.launchSteps == .none || services.environment.classicUpgrade)

    /// Before the migration, onboarding on: a first run's Set Up cmux card, whose cmux Classic row asks the import. Nil when off.
    func firstRunRoute(isFirstRun: Bool) -> FirstRunSetup.Route? {
        guard services.environment.launchSteps == .firstRun else { return nil }
        let route = setup.route(isFirstRun: isFirstRun, replacedKeys: [CLIInstallHandlers.offeredAtLaunchKey], screenReader: NSWorkspace.shared.isVoiceOverEnabled)
        if route == .startCard { DebugTimings.markLaunch("first_run.setup_card_shown") }; self.services.daemon.logger.notice("first run: isFirstRun=\(isFirstRun, privacy: .public) route=\(String(describing: route), privacy: .public) meetChief=\(self.chief.shows, privacy: .public)"); return route // why a launch drew no card (goal next-first-run-setup, walk 46246494182)
    }
    /// After it (``AppEnvironment/launchSteps``): for `.windows` the first-run windows, then this Mac's first launch is finished.
    func showFirstRunSteps(_ route: FirstRunSetup.Route?, isFirstRun: Bool) async {
        guard services.environment.launchSteps == .firstRun, route == .windows else { return }
        await presenter.untilClosed() // a tool window already open stays first: Agents opens after it
        await presenter.showFirstRunSteps(isFirstRun: isFirstRun, source: signInHarnesses) {
            UserDefaults.standard.set(true, forKey: OnboardingWindowPresenter.historyShownKey)
        }
    }

    /// A new person's first launch opens a new agent chat, composer ready, in its own workspace (cmux#48416), after any tool window closes; none over a top page, for terminal-first or over an update from classic's restored work.
    @discardableResult
    func openFirstChat(isFirstRun: Bool, defaults: UserDefaults = .standard) async -> String? {
        await presenter.untilClosed(); await chief.untilEnded() // Home and Meet Chief stay in front until Meet Chief ended
        let terminalFirst = (firstRunChoices.pickedWorkStyle ?? firstRunChoices.currentChoices().workStyle) == .terminal
        guard !services.environment.classicUpgrade, services.agentTabs.canHost(on: services.daemon), services.windows.active?.shownTopPage == nil,
              OnboardingWindowPresenter.claimFirstChat(isFirstRun: isFirstRun, steps: services.environment.launchSteps,
                                                       terminalFirst: terminalFirst, defaults: defaults) else { return nil }
        var spawn = WorkspaceSpawn(cwd: nil)
        spawn.firstChat = AgentPaneSeed()
        do { return try await services.windows.createWorkspace(spawn, into: services.windows.active?.state.id) } catch {
            services.daemon.logger.error("first-run agent chat failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func showImmersiveOnboarding(startingAt stage: ImmersiveStage = .splash, beat: TourBeat = .chat, initialBackdropAlpha: Double = 1, savedPresentationOptions: NSApplication.PresentationOptions? = nil) {
        cookieSyncGate.setHeldForImmersive(true); services.featureFlags.refreshInBackground()
        if let existing = immersiveController, existing.isPresented {
            existing.state.isSignedInToCmux = services.cloud.isSignedIn
            existing.present(startingAt: stage, beat: beat, initialBackdropAlpha: initialBackdropAlpha); return
        }
        let recorded = Set(firstLaunchDefaults.stringArray(forKey: ImmersiveDemoWorkspaceTracker.demoWorkspacesKey) ?? [])
        let hasExistingSetup = services.windows.controllers.count > 1 || services.windows.controllers.contains { $0.window?.styleMask.contains(.fullScreen) == true } || launchFirstWorkspaceID == nil || immersiveFinishedThisLaunch || services.windows.previousLaunch != nil || services.machines.local.store.profiles.count > 1 || services.machines.allWorkspaces.contains { $0.0.id != launchFirstWorkspaceID && !recorded.contains($0.0.id) }
        immersivePreviousUserWindow = hasExistingSetup ? (services.windows.active?.window ?? services.windows.controllers.first { !services.windows.isIncognito(window: $0.state.id) }?.window) : nil
        immersiveDedicatedWindowID = hasExistingSetup ? UUID().uuidString.lowercased() : nil; immersiveDedicatedSpaceID = nil
        if hasExistingSetup { immersivePinnedController = nil }
        let host = ImmersiveOnboardingHostImpl(adapter: self, opticalRegistry: opticalScalerRegistry, defaults: firstLaunchDefaults)
        let controller = ImmersiveOnboardingController(host: host, opticalRegistry: opticalScalerRegistry)
        controller.keepsAppWindowFrame = hasExistingSetup // only a new person's first window takes the walk's own size
        immersiveHost = host; immersiveController = controller; immersiveFlagsUnsubscribe?()
        immersiveFlagsUnsubscribe = controller.state.bindRuntimeFeatureFlags(
            read: { [weak self] in OnboardingFeatureFlags(mobileQRURL: self?.services.featureFlags.peekString(.onboardingMobileQRURL)) },
            isSignedIn: { [weak self] in self?.services.cloud.isSignedIn ?? false },
            refresh: { [weak self] in self?.services.featureFlags.refreshInBackground() },
            observe: { services.featureFlags.observeUpdates($0) },
            recordExposure: { [weak self] s in if s == .mobileQR { _ = self?.services.featureFlags.string(.onboardingMobileQRURL) } },
            openBilling: { [weak self] plan, open in _ = await self?.services.paidPlanUpgrade(open: open).start(plan: PaidPlanUpgrade.plan(plan), source: .palette) },
            signIn: { [weak self] in _ = await self?.services.cloud.auth.signIn() },
            trackEvent: { [weak self] e, p in self?.services.featureFlags.trackEvent(e, properties: p) })
        controller.present(startingAt: stage, beat: beat, initialBackdropAlpha: initialBackdropAlpha, savedPresentationOptions: savedPresentationOptions)
    }

    func closeImmersiveOnboarding(completed: Bool = false) { immersiveController?.dismiss(completed: completed) }

    func noteQuitDuringDemo() { setupModal.noteQuitDuringDemo(immersivePresented: immersiveController?.isPresented == true, defaults: firstLaunchDefaults) }

    func showSetupModal(in targetWindow: NSWindow? = nil, upgradingClassic: Bool = false) {
        let window = targetWindow ?? services.windows.active?.window ?? services.windows.controllers.first(where: { !services.windows.isIncognito(window: $0.state.id) })?.window ?? NSApp?.mainWindow
        guard let window else { cookieSyncGate.setHeldForImmersive(false); return }
        let updater = services.updater
        let canSwitch = AppEnvironment.isDebugCompile || (updater.switchesBuilds && ClassicRelease.offered(to: updater.identity) != nil)
        var restore: (@MainActor () async -> String?)?
        if upgradingClassic && canSwitch {
            restore = { [weak self, weak window] in
                guard let self, let window else { return nil }
                return await self.requestClassic(in: window)
            }
        }
        setupModal.show(in: window, defaults: firstLaunchDefaults,
                        mobileQRURL: services.featureFlags.peekString(.onboardingMobileQRURL),
                        cookieSyncGate: cookieSyncGate, upgradingClassic: upgradingClassic,
                        onSwitchToClassic: restore, prepareClassicSetup: { [weak self] in
                            // An immediate Set up can precede the end of workspace restore.
                            guard let self else { return }
                            await services.settings?.applyClassicUpgradeDefaults(marker: firstLaunchDefaults, log: services.daemon.logger)
                        }, onClose: { [weak self] _ in self?.classicRestoreProgress.modalDidClose() }, makeModel: { makeOnboardingModel() })
        if setupModal.controller?.isPresented == true {
            setupNotice.dismiss()
            // The welcome already offers the switch. Do not ask again underneath it.
            if upgradingClassic { updater.classicSidebar.dismiss() }
        }
    }

    private func requestClassic(in window: NSWindow) async -> String? {
        #if DEBUG
        // Exercise confirmation in Onboarding Paths without downloading or replacing an app.
        let spec = CmuxDialogSpec(usesTransientMaterial: false, title: "Switch back to cmux Classic?",
                                  lines: ["This preview keeps your workspaces open. No app will be installed."],
                                  buttons: [.cancel("Cancel"), CmuxDialogButton(id: "preview", title: "Preview switch", role: .default)],
                                  identifier: "cmux.onboarding.preview-classic")
        let result = await CmuxDialogCenter.shared.present(spec, in: .window(window))
        return result.button == "preview" ? "Preview complete. You’re still in cmux v2." : nil
        #else
        switch await services.updater.switchToClassic() {
        case .cancelled, .quitting: return nil
        case .refused(let reason): return reason
        }
        #endif
    }

    func closeSetupModal(completed: Bool = false) { setupModal.close(completed: completed) }

    /// Reads and clears any leftover immersive-onboarding demo workspace IDs from a crashed/quit launch.
    func consumeCrashedDemoWorkspaces() -> [String] { ImmersiveDemoWorkspaceTracker.consumeCrashed(firstLaunchDefaults) }

    /// Presents immersive onboarding (if not already shown or finished) and defers automatic classic migration
    /// and CLI install prompts until onboarding dismisses; exit returns each window's workspace and the Tour's cleared settings (`ImmersivePriorSelection`).
    func startImmersivePostRestore(firstWorkspace: String?, onboarding: AppOnboardingServices) {
        launchFirstWorkspaceID = firstWorkspace; let prior = ImmersivePriorSelection(windowSelections(), launchMade: firstWorkspace)
        if immersiveController == nil, !immersiveFinishedThisLaunch { showImmersiveOnboarding() }
        immersivePostRestoreTask?.cancel(); immersivePostRestoreTask = Task {
            await untilImmersiveOnboardingFinished()
            guard !Task.isCancelled else { return }
            await ImmersiveTourSettingsStore(defaults: firstLaunchDefaults).restorePending(into: services.settings)
            await onboarding.migrateClassicAtLaunch(firstWorkspace: firstWorkspace)
            prior.reselect(now: windowSelections(), exists: { services.workspace(id: $0) != nil }) { window, id in if let shown = services.windows.controllers.first(where: { $0.state.id == window }) { services.windows.select(id, in: shown.state) } }
            guard !Task.isCancelled else { return }
            if firstTourCompleted == true {
                showSetupModal()
                return
            }
            await CLIInstallHandlers.offerAtLaunch(skipsOnboarding: services.environment.launchSteps.skipsFirstRun)
        }
    }
    private func windowSelections() -> [(window: String, workspace: String?)] { services.windows.controllers.map { (window: $0.state.id, workspace: $0.state.workspaceID) } }

    /// Suspends until the currently presented immersive onboarding finishes or is dismissed;
    /// returns immediately if none is presented or it already finished this launch.
    func untilImmersiveOnboardingFinished() async {
        guard !immersiveFinishedThisLaunch, immersiveController != nil else { return }
        await withCheckedContinuation { immersiveFinishWaiters.append($0) }
    }

    func immersiveOnboardingDidFinish(completed: Bool) {
        let launchTour = services.environment.immersiveOnboarding && !immersiveFinishedThisLaunch
        if !immersiveFinishedThisLaunch { firstTourCompleted = completed }
        FirstLaunchOnboarding(defaults: firstLaunchDefaults).markDemoFinished()
        if !completed { cookieSyncGate.setHeldForImmersive(false) }
        immersiveFlagsUnsubscribe?(); immersiveFlagsUnsubscribe = nil
        let cleanupSpace = immersiveDedicatedSpaceID
        immersiveDedicatedWindowID = nil; immersiveDedicatedSpaceID = nil; immersivePinnedController = nil; immersivePreviousUserWindow = nil
        immersiveController = nil; immersiveHost = nil
        if let space = cleanupSpace {
            let windows = services.windows
            if let conn = services.machines.local.connection { Task { _ = try? await conn.deleteProfile(space, moveTo: nil); windows.spaceInstances.assign(space, to: nil) } } else { windows.spaceInstances.assign(space, to: nil) } // task-owner: one-shot cleanup of temporary onboarding space on exit
        }
        let waiters = immersiveFinishWaiters; immersiveFinishWaiters.removeAll(); for waiter in waiters { waiter.resume() }
        // A replay already restored the user's window. On launch, startImmersivePostRestore owns the handoff.
        if completed && !launchTour { showSetupModal() }
    }
}

extension SavingImportDestination {
    /// Into this app: each batch's pages join its browser profile's omnibar history.
    @MainActor static func app(_ services: AppServices, bookmarks: (any ImportedBookmarkSink)? = nil) -> SavingImportDestination {
        SavingImportDestination(sync: services.onboarding.historySync, bookmarks: bookmarks)
    }

    /// Imported pages join (or leave) their browser profile's omnibar history (bookmarks reach it as bookmark rows).
    static func omnibar(_ cache: TabContentCache) -> ImportHistorySync.Deliver {
        { id, pages, gone in
            let entries = pages.map { BrowserHistoryEntry(url: $0.url, title: $0.title, visitCount: $0.visitCount, lastVisit: $0.lastVisit) }
            await MainActor.run { cache.history(for: BrowserProfileRecord.engineProfile(for: id) ?? .default).apply(merging: entries, forgetting: gone) }
        }
    }
}
