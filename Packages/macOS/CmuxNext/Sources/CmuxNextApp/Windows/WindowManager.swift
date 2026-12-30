import CmuxNextHibernation
import AppKit
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextBridge
import CmuxNextCloud
import CmuxNextDaemon; import CmuxNextDaemonService
import CmuxNextHomeEngine
import CmuxNextHomeModel
import CmuxNextLayout
import CmuxNextWakeups
import CmuxNextWindowRules
import Observation

/// Opens, restores, closes, and persists windows.
///
/// Two kinds of state, two owners (user requirement 2026-09-29):
/// - `registry` (app-wide): which workspaces each window lists and which
///   windows exist. Transitions are in `WindowManager+Membership`.
/// - `WindowState` (one per window, in `states`): everything else the
///   window owns. Outlives its controller while the window is registered.
///
/// Controllers follow the registry declaratively (`sync`). A window exists
/// only while it owns a workspace (`WindowRegistry`); the one exception is
/// the launch window, which shows the daemon's connecting state before any
/// membership exists and is registered once it receives workspaces. Both persist in
/// the daemon's `personal` frontend projection (architecture.md 1), written
/// on every selection or focus change (geometry 500 ms after it settles)
/// and flushed on quit (WindowRecordSaver).
final class WindowManager {
    unowned let services: AppServices
    /// A fresh launch can start before the daemon has supplied its saved windows.
    /// Those windows take precedence, including a deliberate selection of Chief.
    private(set) var startsInWorkspace: Bool
    private var presentedClassicWelcome = false
    let registry = WindowRegistryStore()
    private(set) var controllers: [WindowController] = [] { didSet { services.windowsDidChange() } } // none left: background mode (cx-ghagp)
    /// Per-window state by window id, for every registered window.
    var states: [String: WindowState] = [:]
    private weak var lastActive: WindowController?
    /// The cmux window the event in dispatch came from (`dispatching(eventFrom:_:)`).
    var eventOrigin: EventOrigin?
    var willPresent: ((NSWindow) -> Bool)?; var stageZeroActive: (() -> Bool)?; var onPresent: ((WindowController) -> Void)?
    /// Writes the window records (WindowRecordSaver).
    lazy var recordSaver = WindowRecordSaver(manager: self)
    private var loadObservation: Task<Void, Never>?
    var membershipObservation: Task<Void, Never>?
    /// Records connected sessions in the home session (rooms, data-model.md 1.1).
    /// A refused record is logged and counted, not shown (the person cannot act on it).
    private(set) lazy var sessionRegistrar = SessionRegistrar(machines: services.machines)
    /// New workspaces windows asked for before the daemon reported them (`WorkspaceClaims`).
    var claims = WorkspaceClaims()
    /// Switcher hidden (#48355): a workspace moved into a window on another space, selected there once its pin shows it while the
    /// window still shows what it showed at the move (`since`) or that workspace: a pick made since wins.
    var pinSelections: [String: (window: String, since: String?)] = [:]
    /// Windows to open behind (automation, Option).
    var behindWindows: Set<String> = []
    /// While ``fileOpenedMachine(of:into:)`` re-runs reconcile: a window that pass opens files nothing again.
    var fillingOpenedMachine = false
    /// Restored windows but the front one, not shown yet (`present`); `keepsOrder` while one shows alone or relaunches.
    private var restacking: Set<String> = []; var keepsOrder = false
    /// Frames for windows that open once their claimed workspace arrives.
    var pendingFrames: [String: CGRect] = [:]
    /// Sidebar slots for new workspaces, applied once the daemon reports them (`applyPendingPlacements`).
    var pendingPlacements: [String: PendingPlacement] = [:] { didSet { PendingWorkspaceRows.shared.placements(from: oldValue.keys, to: pendingPlacements.keys) } }
    /// Registration order survives a daemon snapshot that reports several creates together.
    var pendingPlacementOrder: [String] = []
    /// Retries the placements whose wait for the window's current row ran out (`applyPendingPlacements`).
    let anchorRetry = DemandTimer(owner: "WindowManager.anchorRetry")
    /// Windows none of whose workspaces a machine reports yet (just created,
    /// or saved with workspaces that are gone or on a Cloud machine still
    /// connecting): kept off screen until their content is installed, so no
    /// window ever shows without a workspace. The value asks for
    /// bring-to-front on present.
    var awaitingContent: [String: Bool] = [:]
    /// Transitions that broke a window invariant (`WindowInvariants`).
    private(set) var invariantViolations = 0
    /// Machine each workspace was last seen on, to tell "gone" from "its
    /// machine is still connecting".
    var seenMachine: [String: String] = [:]
    /// Windows being closed by the registry (not by the user).
    var programmaticCloses: Set<String> = []
    typealias RestorePhase = WindowRestorePhase
    private(set) var restorePhase: RestorePhase = .waitingLaunch
    var maySaveWindows: Bool { restorePhase == .restored(recordsInstalled: true) }
    var restored: Bool { switch restorePhase { case .restored, .restoring(.applying): true; default: false } }
    var restoreGaveUp: Bool { switch restorePhase { case .gaveUp, .restoring(.givingUp): true; default: false } }
    var restoring: Bool { if case .restoring = restorePhase { true } else { false } }
    var savedWindowsUnread: Bool { !maySaveWindows }
    private func transitionRestore(_ next: RestorePhase) { assert(restorePhase.canTransition(to: next), "invalid restore transition \(restorePhase) -> \(next)"); restorePhase = next }
    var layoutCache: LayoutCacheLaunch?; var plannedLaunchFrame: CGRect?; var launchFrameGuard = LaunchWindowFrameGuard() // launch layout cache, pre-open frame & post-open move guard
    var restoreClosed = RestoreClosedWindows() // windows closed before restore finished (cx-ghagp)
    let deferredWindows = DeferredWindows(afterFrame: { AfterFrameCommit().run($0) }) // non-front restored windows, one per turn
    var closedLaunchWindowID: String? { restoreClosed.launchWindowID }
    var previousLaunch: PreviousLaunch? // windows open at previous quit (nil before restore or when empty)
    var launchWindowID: String? // unregistered launch window until it receives workspaces or closes
    var launchFocus: LaunchFocusChoice? // what the launch window showed from the saved state: the restore keeps a pick made since
    private var placedWindows = 0 // cascade ordinal for `TestWindowPlacement`
    private(set) var isTerminating = false
    var ordersWindowsIn = true // false in tests: windows are created off screen
    var reopenCreating = false // a reopen with no window is making one (`reopenOrCreateWindow`): another reopen meanwhile makes none
    var fullScreenRestoreReady = false // restore finished: windows saved in full screen may enter it
    var fullScreenRestoreRunning = false // a restored window is entering full screen (one at a time)
    var onFirstWindow: ((WindowController) -> Void)?
    var onContentDidAppear: ((WindowController) -> Void)? // window installed workspace content (launch links wait for it)
    private var contentWaiters: [String: [(workspaceID: String, body: () -> Void)]] = [:] // one-shot waiters per window id
    var incognitoSession: BrowserProfileID? // off-the-record browser profile while any incognito window is open
    var incognitoSpaces: [String: ProfileID] = [:] // window id -> space, deleted with its window
    let incognitoSpaceMarks = IncognitoSpaceMarks(), spaceInstances = SpaceInstances() // and separate windows' spaces (`WindowManager+SharedSpaces`)
    lazy var incognitoLedger = IncognitoWorkspaceLedger.forApplication(bundleIdentifier: Bundle.main.bundleIdentifier)
    var pendingEphemeralWindows: [String] = [] // incognito windows awaiting their ephemeral workspace
    lazy var agentIncognito = AgentIncognitoSessions(offTheRecord: services.browserStores.offTheRecord) { [weak self] in await self?.closeAgentWorkspace($0) }
    var incognitoTabHomes: [String: String] = [:] // incognito window of each tab it lists
    var incognitoHistoryReset: (() -> Void)? // clears in-memory omnibar history for incognito session

    init(services: AppServices) {
        self.services = services
        startsInWorkspace = services.environment.needsInitialWorkspace
        WindowActivation.didOrder = { [weak self] window, inFront in self?.windowDidOrder(window, inFront: inFront) }
    }

    /// The registry's recency (the window order, saved as `WindowRecord.order`) follows each order and key change.
    func windowDidOrder(_ window: NSWindow, inFront: Bool) {
        if inFront { eventDidBringForward(window) }
        guard !keepsOrder, let id = controllers.first(where: { $0.window === window })?.state.id else { return }
        registry.apply { if inFront { $0.activate(id) } else { $0.moveToBack(id) }; return WindowRegistry.Changes() }; if restored, !isTerminating { recordSaver.layoutCache.note() }
    }

    /// The window actions without an explicit target act in: during an input event's dispatch the
    /// window the event came from (`dispatching(eventFrom:_:)`), else the key window's, else the frontmost
    /// on screen by the registry's recency (every key change and `WindowActivation` order, also one in front
    /// without the keys, which `lastActive` misses), else the last active one. A CLI run with no key window acts
    /// in the window in front, never the first opened (Leo 2026-11-16: "idk why you guys opened a new window").
    var active: WindowController? {
        if let origin = eventOriginWindow { return origin }
        if let key = services.keyWindowSource(), let controller = owner(of: key) { return controller }
        let shown = controllers.filter { $0.window.map(isOnScreen) ?? false }.map(\.state.id)
        return (registry.value.mostRecent(of: shown) ?? registry.value.mostRecent(of: controllers.map(\.state.id))).flatMap(controller(for:)) ?? lastActive ?? controllers.first
    }

    /// Whether a window is on screen for ``active``; a test that never orders its windows in sets its own.
    var isOnScreen: @MainActor (NSWindow) -> Bool = { $0.isVisible && !$0.isMiniaturized }

    /// The controller whose window is `window` or owns it: a sheet, a
    /// Chromium page window, the palette or another panel over it.
    func owner(of window: NSWindow) -> WindowController? {
        var current: NSWindow? = window
        while let candidate = current {
            if let controller = controllers.first(where: { $0.window === candidate }) { return controller }
            current = candidate.sheetParent ?? candidate.parent
        }
        return nil
    }

    func didActivate(_ controller: WindowController) {
        lastActive = controller
        if services.environment.relaunchBehind != nil { presentClassicWelcomeIfNeeded(in: controller) }
        if keepsOrder { return }
        registry.apply { $0.activate(controller.state.id); return WindowRegistry.Changes() }; if restored, !isTerminating { recordSaver.layoutCache.note() }
    }

    /// Records invariant breaks found after a transition (a fault in debug
    /// builds). Nothing is repaired here, so a lifecycle bug stays visible.
    func noteInvariantViolations(_ problems: [String]) {
        invariantViolations += problems.count
        for problem in problems {
            #if DEBUG
            WindowInvariants.logger.fault("window invariant: \(problem, privacy: .public)")
            #else
            WindowInvariants.logger.error("window invariant: \(problem, privacy: .public)")
            #endif
        }
    }

    func controller(for windowID: String) -> WindowController? { controllers.first { $0.state.id == windowID } }

    /// The window's state, created on first use.
    func state(for windowID: String) -> WindowState {
        if let state = states[windowID] { return state }
        let state = registry.closeSelection.watch(WindowState(id: windowID, focusInput: services.focusInput, output: services.environment.output), gesture: ActionRunScope.isPersonsAction)
        state.onProfileChange = { [weak self] in self?.registry.spaceEntered(windowID); self?.spaceDidChange() }
        states[windowID] = state
        return state
    }

    // MARK: Restore

    /// Opens one window at once (launch snapshot or connecting state), then restores saved windows once loaded.
    func restoreWhenLoaded() {
        registry.isLaunching = !restored
        if controllers.isEmpty, !LaunchSnapshotWindow(manager: self).show() {
            let id = UUID().uuidString.lowercased(); launchWindowID = id
            makeController(for: WindowRegistry.Window(id: id, frame: services.daemon.launchSnapshotWindows?.lastFrame?.rect,
                                                      display: services.daemon.launchSnapshotWindows?.lastDisplay))
        }
        let store = services.daemon.store; DebugTimings.markLaunch("window.restore_wait_start") // the wait on the daemon's first tree
        store.whenLoaded { [weak self] in // in the turn the tree applies, not a main-queue job later (DaemonStore.whenLoaded)
            guard let self, !isTerminating else { return }; DebugTimings.markLaunch("window.restore_wait_end")
            if #available(macOS 26, *) { loadObservation = Task.immediate { [weak self] in await self?.restore() } } else { loadObservation = Task { [weak self] in await self?.restore() } } // task-owner: one restore; cancelled at quit
        }
    }

    private func finishRestoreIfNeeded() {
        switch restorePhase {
        case .restoring(.reading): transitionRestore(.waitingLaunch)
        case .restoring(.givingUp): transitionRestore(.gaveUp)
        case .restoring(.applying): transitionRestore(.restored(recordsInstalled: false))
        case .waitingLaunch, .restored, .gaveUp: break
        }
    }

    private func restore() async {
        guard !restored, !restoring else { return }
        transitionRestore(.restoring(.reading))
        defer {
            finishRestoreIfNeeded(); WindowActivation.finishRelaunchToFront(window: nil, ordersWindowsIn: false, noActivate: services.environment.noActivate, stageZeroActive: stageZeroActive?() == true)
            services.notifications.feedDriver?.run() // feed handoff waited for incognito classification (#31210)
            restoreClosed.restoreEnded(in: registry.value, applied: services.daemon.store.appliedSequence) { self.services.workspace(id: $0) != nil }
        }
        // A stale launch snapshot (WindowRules+Launch) is dropped; on a live shown workspace only after the saved windows load (WindowRules+LaunchKeep).
        let isLive = { (id: String) in self.services.machines.workspace(id: id) != nil }; var stale: (id: String, state: WindowState)?
        if let launch = launchWindowID, let state = controller(for: launch)?.state, WindowRules().launchSnapshotIsStale(snapshot: services.daemon.launchSnapshotRegistryID,
            live: services.daemon.store.registryID, shown: state.workspaceID, listed: registry.provisional[launch], isLive: isLive) {
            services.daemon.launchSnapshotWindows = nil; if state.workspaceID.map(isLive) == true { stale = (launch, state) } else { state.adopt(WindowRecord(id: launch)) } }
        registry.clearProvisional(); DebugTimings.markLaunch("daemon_snapshot_loaded")
        let saved = await readSavedWindows()
        guard !Task.isCancelled, !isTerminating else { return }
        if let stale, launchWindowID == stale.id, !WindowRules().launchKeepsDrawn(shown: stale.state.workspaceID, page: stale.state.page?.rawValue, front: saved.flatMap { saved in
            WindowRegistry(records: saved.windows).frontOpen(where: hasMirroredWorkspace).flatMap { id in saved.windows.first { $0.id == id } } }, isLive: isLive) { stale.state.adopt(WindowRecord(id: stale.id)) }
        // No saved session to tell a first run by: Meet Chief does not start, and Chief's welcome is not held.
        guard let document = saved else { transitionRestore(.restoring(.givingUp)); services.onboarding.chief.begin(freshInstall: false); return reconcileMembership() }
        if !document.windows.isEmpty { startsInWorkspace = false }
        // Incognito workspaces and spaces a crashed run left on a daemon without state resources: the app's ledger owns them, so they close, never
        // shown. A daemon with state resources closes its ephemeral workspaces at its next start; until then they show incognito only (its flags).
        if let home = services.machines.local.connection {
            for space in await incognitoLedger.loadSpaces() { _ = try? await home.deleteProfile(ProfileID(rawValue: space), moveTo: nil) }
        }
        let leftover = await incognitoLedger.load() + services.onboarding.consumeCrashedDemoWorkspaces()
        IncognitoLeftovers.discard(leftover, self)
        await EphemeralWorkspaces.awaitFlags(self)
        let launchWorkspace = FirstWorkspaceLaunch(manager: self)
        let firstWorkspace = await launchWorkspace.create(leftover: leftover)
        // Its create replied, but the store can list it after this restore ended.
        if let first = firstWorkspace, services.daemon.store.workspace(id: first) == nil {
            let barrier = await services.daemon.connection?.eventSequence() ?? 0
            restoreClosed.awaiting([first], barrier: barrier)
        }
        guard !Task.isCancelled, !isTerminating else { return }
        transitionRestore(.restoring(.applying))
        let restoredRegistry = WindowRegistry(records: document.windows)
        if let launch = PreviousLaunch.restoredNow(restoredRegistry) { previousLaunch = launch }
        let adopted = adoptLaunchWindow(restoredRegistry, records: document.windows)
        if adopted == nil { placeLaunchWindow(document) }
        if let adopted, let cached = layoutCache?.window(adopted.state.id)?.panes, let mark = adopted.content?.layoutModel.layoutCacheDrift(
            cached: cached, bounds: adopted.window?.contentView?.bounds) { DebugTimings.markLaunch(mark) } // layout_cache.exact: the first frame was the final one
        // The closed launch window stood for the saved window it would have become.
        if closedLaunchWindowID != nil, let front = restoredRegistry.frontOpen(where: hasMirroredWorkspace) { restoreClosed.closed(front) }
        for record in document.windows where states[record.id] == nil {
            let state = registry.closeSelection.watch(WindowState(record: record, focusInput: services.focusInput, output: services.environment.output), gesture: ActionRunScope.isPersonsAction)
            state.onProfileChange = { [weak self, id = record.id] in self?.registry.spaceEntered(id); self?.spaceDidChange() }
            states[record.id] = state
        }
        rememberMachines(of: document)
        if !restoredRegistry.windows.isEmpty {
            registry.apply { registry in
                registry = restoredRegistry
                restoreClosed.keepClosed(&registry)
                return WindowRegistry.Changes()
            }
        }
        reconcileMembership()
        // No saved window open (the last one closed, then quit, or the open ones' workspaces ended meanwhile): a relaunch restores
        // only what was open at quit (#31514). Closed windows keep their workspaces; the launch window opens `firstWorkspace`, else what the launch rule says.
        let opensFresh = restoreClosed.windows.isEmpty && !registry.value.windows.isEmpty && !registry.value.windows.contains(where: \.isOpen)
        if opensFresh, let launch = launchWindowID {
            if let first = firstWorkspace {
                claimNew(workspaceID: first, window: launch)
            } else if FirstWorkspaceLanding().opensWithNoSavedWindowOpen(
                classicHome: services.home.dock.isClassic, homeEnsured: services.home.homeWorkspaceID != nil,
                homeListed: services.home.homeWorkspace != nil) == .newTab {
                Task { _ = await createWorkspace(into: launch, newTabPage: launchWorkspace.opensComposer) }
            }
        }
        // Restored windows but the front one come back at their saved place, in any content arrival order.
        restacking = Set(registry.value.openRecency.dropFirst())
        // Only the front window is made now: the others follow its frame (cmux-window-rules `restore`).
        deferredWindows.queue(WindowRules().restoredLater(registry.value.recency.map { .init(id: $0, open: registry.value.window($0)?.isOpen == true, made: controller(for: $0) != nil) }, adopted: adopted?.state.id))
        sync(previous: [:])
        // Registered now (it received workspaces): an ordinary window. If
        // it has none (the daemon failed to create one), it keeps showing
        // the startup state and is registered when workspaces arrive.
        if let launch = launchWindowID, registry.value.window(launch) != nil { launchWindowID = nil }
        // Other windows took every workspace: the unregistered launch window
        // has nothing to show and closes.
        if !opensFresh, let launch = launchWindowID, !registry.value.windows.isEmpty, let controller = controller(for: launch) {
            launchWindowID = nil
            states[launch] = nil
            closeProgrammatically(controller)
        }
        // The adopted window is the frontmost saved one; keep it in front. It was presented at
        // launch already: raise it, never present it again, which under no-activate orders a
        // window behind the others and would save it last in the window order.
        if let adopted, controllers.count > 1, ordersWindowsIn, let window = adopted.window, stageZeroActive?() != true { WindowActivation.show(window, .raise) }
        WindowActivation.finishRelaunchToFront(window: (adopted ?? active ?? controllers.first)?.window, ordersWindowsIn: ordersWindowsIn, noActivate: services.environment.noActivate, stageZeroActive: stageZeroActive?() == true)
        observeMembership()
        sessionRegistrar.start()
        registry.isLaunching = false
        fullScreenRestoreReady = true
        enterRestoredFullScreens()
        // Its New Tab page or Home; not after the person closed a window meanwhile: revealing it
        // opens a window again (the Home workspace shows before the restore finished).
        if restoreClosed.windows.isEmpty { FirstWorkspaceLaunch(manager: self).land(firstWorkspace, leftover: leftover) }
        // A relaunch lands where the person was, that workspace and tab or Home (cmux-window-rules `launch::landing`); a saved workspace the daemon lacks: Home.
        if restoreClosed.windows.isEmpty, firstWorkspace == nil, !opensFresh, let front = registry.value.frontOpen(where: { _ in true }), let controller = controller(for: front),
           let landing = document.windows.first(where: { $0.id == front }).flatMap({ WindowRules().launchLanding(front: $0, workspace: services.workspace(id:)) }) {
            if case let .workspace(id, pane, tab) = landing, controller.state.workspaceID != id || controller.content?.workspace.id != id {
                if let pane, let tab { controller.state.selection.select(tab, in: pane) }; select(id, in: controller.state); controller.showWorkspace(requested: id)
            } else if !startsInWorkspace, landing == .home(why: "unknownWorkspace") { controller.state.watchRestore(); WindowRules().landHomeWhenReady({ [weak self, weak controller] in .init(window: front, active: self?.active?.state.id, windowOpen: self?.registry.value.window(front)?.isOpen == true, homeReady: self?.services.home.homeWorkspace != nil, moved: controller?.state.awayFromRestore ?? true, movedSinceRestore: controller?.state.restoreWatch?.left ?? true) }) { [weak self] in if let self, let state = self.controller(for: $0)?.state { AppActions.showHome(self.services, in: state) } } } // Home once listed (`launch::pending_home`), in the saved front window
        }
        if restoreClosed.windows.isEmpty, startsInWorkspace { launchWorkspace.landOnWorkspace() }
        // Classic cmux's session, then another install's import offer, come once after restore: the restored registry never overwrites where workspaces land.
        let onboarding = AppOnboardingServices(owner: services.onboarding)
        let isFirstRun = firstWorkspace != nil && document.windows.isEmpty // Meet Chief decides before Home's welcome:
        services.onboarding.chief.begin(freshInstall: isFirstRun && !startsInWorkspace && ChiefIntroStore(defaults: .standard).welcomePending)
        if services.environment.immersiveOnboarding {
            services.onboarding.startImmersivePostRestore(firstWorkspace: firstWorkspace, onboarding: onboarding)
        } else {
            Task {
                let showSetup = services.environment.setupModalOnboarding
                let route = showSetup ? nil : services.onboarding.firstRunRoute(isFirstRun: isFirstRun)
                // Show a missed welcome before migration. Background updates wait for activation.
                let canPresentWelcome = services.environment.relaunchBehind == nil
                if showSetup, services.environment.showsClassicWelcome, canPresentWelcome, !presentedClassicWelcome {
                    services.onboarding.showSetupModal(upgradingClassic: true)
                    if services.onboarding.setupModalController?.isPresented == true {
                        presentedClassicWelcome = true
                    }
                }
                // Migration owns its ledger, retry and failure notice. It must run
                // once after restore even if setup is skipped or never opened.
                let restoredClassic = await onboarding.migrateClassicAtLaunch(firstWorkspace: firstWorkspace)
                if showSetup {
                    if services.environment.showsClassicWelcome {
                        // The Classic welcome is normally mounted while its launch
                        // window is being ordered in. If that callback was missed,
                        // present it once after restore, without replaying a welcome
                        // the person already dismissed during this launch.
                        if canPresentWelcome, !presentedClassicWelcome {
                            services.onboarding.showSetupModal(upgradingClassic: true)
                            if services.onboarding.setupModalController?.isPresented == true {
                                presentedClassicWelcome = true
                            }
                        }
                    } else {
                        services.onboarding.showSetupModal()
                    }
                    return
                }
                // Keep the sidebar offer non-blocking. The separate settings
                // import and CLI dialogs can wait for a launch without setup, or one that finishes the update from Classic.
                guard !services.environment.offersWorkStyle, !restoredClassic else { return }
                await onboarding.offerInstallImportAtLaunch()
                await services.onboarding.showFirstRunSteps(route, isFirstRun: isFirstRun)
                // The first workspace already contains the selected work style.
                if !self.startsInWorkspace { await services.onboarding.openFirstChat(isFirstRun: isFirstRun) }
                // Then, once per channel: `cmux` in Terminal that would not run this app.
                await CLIInstallHandlers.offerAtLaunch(skipsOnboarding: services.environment.launchSteps.skipsFirstRun)
            }
        }
        transitionRestore(.restored(recordsInstalled: true))
        recordSaver.scheduleSave()
        deferredWindows.start(make: { [weak self] id in self.flatMap { manager in manager.registry.value.window(id).flatMap { $0.isOpen && manager.controller(for: id) == nil ? manager.makeController(for: $0) : nil } } != nil },
                              stopped: { [weak self] in self?.isTerminating ?? true }, done: { [weak self] in DebugTimings.markLaunch("deferred_windows_restored"); self?.active?.reservedContent.fill() })
    }

    /// Window `id`'s controller, made now when it still waits for its turn (a show aimed at it never waits).
    func liveController(for id: String) -> WindowController? { controller(for: id) ?? (deferredWindows.makeNow(id) ? controller(for: id) : nil) }

    /// The saved window records, kept pending through timeouts and reconnects. A cancelled or
    /// permanent failure returns nil, never an empty saved session. Saves stay blocked until
    /// restore installs the returned records. Each attempt uses the current connection's store.
    func readSavedWindows(_ read: SavedWindowsRead = SavedWindowsRead(),
                          load: ((Duration) async throws -> WindowStateDocument)? = nil) async -> WindowStateDocument? {
        if restorePhase == .restored(recordsInstalled: true) { transitionRestore(.restored(recordsInstalled: false)) }
        let daemon = services.daemon
        let load = load ?? { deadline in
            guard let windowState = daemon.windowState else { throw DaemonError.notConnected }
            return try await windowState.load(timeout: deadline)
        }
        switch await read.run(waitUntilReady: { try await daemon.waitForReadySnapshot() }, load) {
        case .loaded(let saved): spaceInstances.load(saved.spaceInstances); return saved // separate windows' spaces before any window lists them
        case .unread(let error):
            daemon.logger.error("saved windows unread, kept unwritten: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The launch window takes the frontmost saved window's identity and
    /// state, so relaunch shows it without opening a second window. With
    /// nothing saved it stays the only window and receives every workspace.
    private func adoptLaunchWindow(_ restored: WindowRegistry, records: [WindowRecord]) -> WindowController? {
        guard let launchID = launchWindowID, let launch = controller(for: launchID),
              let front = restored.frontOpen(where: hasMirroredWorkspace),
              let record = records.first(where: { $0.id == front }) else { return nil }
        // A workspace a person or the API picked since the launch window showed outlives the saved one (launch-TTI round 11).
        let keptWorkspace = launchFocus?.keptWorkspace(now: launch.state.workspaceID, listed: Set(restored.window(front)?.workspaceIDs ?? []).contains)
        launchFocus = nil
        launch.state.adopt(record)
        launchWindowID = front
        launchWindowAdopted(from: launchID, as: front)
        states[launchID] = nil
        states[front] = launch.state
        if let keptWorkspace { select(keptWorkspace, in: launch.state) }
        launch.sidebar.container.restoreIfChanged(width: record.sidebarWidth.map { CGFloat($0) }, presentation: record.sidebarHidden ? .hidden : .shown)
        if services.environment.testWindow == nil, let frame = restored.window(front)?.frame { launchFrameGuard.placeIfAllowed(launch.window, restored: frame, display: restored.window(front)?.display, defaultSize: WindowController.defaultSize, adoptedWindowID: front) }
        return launch
    }

    /// No saved window can show now (their workspaces ended, or the last window closed): the
    /// launch window opens where the front window last was (#25568).
    private func placeLaunchWindow(_ document: WindowStateDocument) {
        guard services.environment.testWindow == nil, let launch = launchWindowID.flatMap(controller(for:)),
              let frame = document.lastFrame?.rect else { return }
        launchFrameGuard.placeIfAllowed(launch.window, restored: frame, display: document.lastDisplay, defaultSize: WindowController.defaultSize)
    }

    func restoresSession(_ id: String) -> Bool { registry.restoresSession(id, launchWindow: launchWindowID, saved: previousLaunch?.windowIDs) }

    // MARK: Controllers

    /// Creates the controller of registered window `id`.
    @discardableResult
    func makeController(for window: WindowRegistry.Window) -> WindowController {
        DebugTimings.markLaunch("window.make_start"); let state = state(for: window.id) // the first window's marks (startup-tti)
        // A frame its caller chose (tear-off, Move to New Window) is kept; only the launch and
        // restored windows move to the launch display (#51115).
        let chosen = pendingFrames.removeValue(forKey: window.id), isLaunch = window.id == launchWindowID
        let cached = chosen == nil && (restoring || !restored) ? layoutCache?.window(opening: window.id, isLaunch: isLaunch) : nil
        let launchFrame = isLaunch && chosen == nil && !restored ? plannedLaunchFrame : nil
        let savedFrame = launchFrame ?? window.frame ?? chosen ?? cached.flatMap { layoutCache?.restoredFrame(for: $0.id) }; if isLaunch { launchFrameGuard.noteOpened(savedFrame: savedFrame != nil, windowID: (launchFrame != nil ? layoutCache?.front?.id : nil) ?? (window.frame != nil ? window.id : cached?.id)) }
        var frame = savedFrame.map { WindowPlacementFallback.visible($0, display: window.display) }
        let placement = WindowPlacement.testScreen == nil ? nil : services.environment.testWindow // nil once a parked copy is reopened
        if let placement, let placed = placement.windowFrame(ordinal: placedWindows, visibleFrames: NSScreen.screens.map(\.visibleFrame)) {
            frame = placed
            placedWindows += 1
        } else if chosen == nil, restoring || !restored,
                  let placed = LaunchDisplay.placed(frame, defaultSize: WindowController.defaultSize, cascade: controllers.count) {
            frame = placed
        }
        let controller = WindowController(state: state, services: services, frame: frame); DebugTimings.markLaunch("window.init_done")
        controller.window?.animationBehavior = Motion.panes.windowOpenBehavior(restoring: restoresSession(window.id)) // REOPEN-F2: a restore shows in place; a new window opens like one (#38128)
        DebugTimings.markLaunch("window.animation_set"); let sidebar = state.sidebarWidth == nil && window.id == launchWindowID ? cached?.sidebar : nil // a record's sidebar always wins
        controller.sidebar.restore(width: state.sidebarWidth ?? sidebar?.width, hidden: sidebar?.collapsed ?? state.sidebarHidden); DebugTimings.markLaunch("window.sidebar_restored")
        if registry.value.isIncognito(window.id) { controller.showIncognitoBadge() }
        services.dragSession.installWorkspaceHandoff(on: controller); DebugTimings.markLaunch("window.handoff_installed")
        controllers.append(controller)
        // Its content goes in before it is ordered in (the launch snapshot's workspace, else the
        // connecting state), so its first frame on screen draws it, never the backdrop alone; the
        // controller's own observer would install it a main-actor hop later.
        DebugTimings.markLaunch("window.configured"); controller.showWorkspace(requested: state.workspaceID); DebugTimings.markLaunch("window.workspace_shown")
        // A window none of whose workspaces is mirrored yet stays off screen
        // until `contentDidAppear` (never an empty frame). The launch window
        // (no workspaces) shows the connecting state at once.
        if controller.content != nil || hasMirroredWorkspace(window) || window.workspaceIDs.isEmpty {
            present(controller)
        } else {
            awaitingContent[window.id] = false
        }
        if controllers.count == 1 { onFirstWindow?(controller) }
        return controller
    }

    /// True when a machine reports at least one of `window`'s workspaces.
    func hasMirroredWorkspace(_ window: WindowRegistry.Window) -> Bool { window.workspaceIDs.contains { services.machines.workspace(id: $0) != nil } }

    /// Runs `body` once `controller` next shows a workspace, if that is
    /// `workspaceID`.
    /// `body` keeps the view-change permission of the run that called this.
    func afterNextContent(in controller: WindowController, showing workspaceID: String, _ body: @escaping () -> Void) {
        let run = ActionRunScope.current
        contentWaiters[controller.state.id, default: []].append((workspaceID, { ActionRunScope.carrying(run, body) }))
    }

    /// The window installed its first workspace content: a window kept off
    /// screen for it is ordered in now.
    func contentDidAppear(_ controller: WindowController) {
        defer {
            onContentDidAppear?(controller)
            let shown = controller.content?.workspace.id
            for waiter in contentWaiters.removeValue(forKey: controller.state.id) ?? [] where waiter.workspaceID == shown {
                waiter.body()
            }
        }
        guard let front = awaitingContent.removeValue(forKey: controller.state.id) else { return }
        present(controller)
        if front { bringToFront(controller) }
    }

    /// Mount before ordering the launch window in, or when a silent update first comes forward.
    private func presentClassicWelcomeIfNeeded(in controller: WindowController) {
        guard services.environment.showsClassicWelcome, !presentedClassicWelcome, ordersWindowsIn,
              !isIncognito(window: controller.state.id), let window = controller.window else { return }
        services.onboarding.showSetupModal(in: window, upgradingClassic: true)
        presentedClassicWelcome = services.onboarding.setupModalController?.isPresented == true
    }

    /// Prepare the first workspace off screen. The dedicated tour restores it on exit.
    private func waitsForLaunchTour(_ id: String) -> Bool {
        guard startsInWorkspace, services.environment.immersiveOnboarding,
              let demo = services.onboarding.immersiveDedicatedWindowID, id != demo else { return false }
        return !services.onboarding.immersiveFinishedThisLaunch && services.onboarding.immersiveController?.isPresented == true
    }

    /// Orders a new window in without taking focus under no-activate.
    func present(_ controller: WindowController) {
        defer { if controller.state.id == launchWindowID { launchFrameGuard.notePresented(controller.window) } }
        controller.sidebar.sectionsPass?.completeFirstFrame(); DebugTimings.markLaunch("window.present.sections_done") // the first frame reads each band item's value (SidebarFirstFrame)
        // Tests: never on the user's display. Otherwise one rule: under no-activate behind the others (in front on a test screen), never key.
        let behind = behindWindows.remove(controller.state.id) != nil
        services.background.windowWillAppear(activates: !behind && ordersWindowsIn); DebugTimings.markLaunch("window.present.background_done") // leave background mode first (cx-ghagp)
        if services.environment.relaunchBehind == nil { presentClassicWelcomeIfNeeded(in: controller) }
        let restacks = restacking.remove(controller.state.id) != nil
        if ordersWindowsIn, let window = controller.window, controller.state.id == services.onboarding.immersiveDedicatedWindowID, services.onboarding.immersiveController?.adoptDedicatedWindowBeforePresent(window) == true { onPresent?(controller); return }; if ordersWindowsIn, let window = controller.window, controller.state.id == launchWindowID, willPresent?(window) == true { onPresent?(controller); return enterRestoredFullScreens() }
        if ordersWindowsIn, !waitsForLaunchTour(controller.state.id), let window = controller.window,
           !(restacks && WindowActivation.restack(window, in: registry.value.recency.map { self.controller(for: $0)?.window })) {
            // A restored window shown alone comes forward without key; the order keeps its saved place.
            let kept = keepsOrder; DebugTimings.markLaunch("window.present.show_start")
            keepsOrder = restacks
            WindowActivation.show(window, restacks ? .bringForward : behind ? .presentBehind : .present); DebugTimings.markLaunch("window.ordered_front")
            keepsOrder = kept
        }
        onPresent?(controller)
        enterRestoredFullScreens()
    }

    /// With `CMUX_NEXT_NO_ACTIVATE=1`, bring the window forward without making it key.
    /// An action run without view-change permission brings nothing forward.
    func bringToFront(_ controller: WindowController, intent: WindowActivation.Intent = .raise) {
        guard ActionRunScope.viewChangeAllowed() else { return }
        if awaitingContent[controller.state.id] != nil {
            awaitingContent[controller.state.id] = true
            return
        }
        guard ordersWindowsIn, !waitsForLaunchTour(controller.state.id), let window = controller.window else { return }
        WindowActivation.show(window, intent)
    }

    func windowWillClose(_ controller: WindowController) {
        let id = controller.state.id
        controllers.removeAll { $0 === controller }
        if lastActive === controller { lastActive = nil } // S22: a closed window is never active, even if retained.
        awaitingContent[id] = nil
        contentWaiters[id] = nil
        restacking.remove(id)
        controller.teardown()
        if programmaticCloses.remove(id) != nil || isTerminating { return }
        if id == launchWindowID {
            // The unregistered launch window: nothing to hand over. It often wears the saved front
            // window's id, so the restore must not open that one again either.
            if restoring || !restored { restoreClosed.closed(id, launch: true) }
            launchWindowID = nil
            states[id] = nil
            return
        }
        userClosed(id)
    }

    /// Flushes state and stops saving (quit). The records go first: they
    /// never hold an incognito window, and a slow daemon close of an
    /// incognito workspace must not keep them past the quit step's limit.
    func prepareForTermination() async {
        loadObservation?.cancel()
        recordSaver.geometryTimer.cancel(); await recordSaver.launchRecord.flush()
        await recordSaver.launchImages.captureForQuit() // the last frames, before the record's last write
        await recordSaver.flushSaves()
        await closeIncognitoWindowsForTermination()
        await recordSaver.flushSaves(); await recordSaver.launchRecord.flush(); await recordSaver.layoutCache.flush()
        stopSavingForTermination()
        // Chromium stops later, as the last quit step (QuitSteps).
    }

    /// Stops saving for the quit at once: also when ``prepareForTermination()``
    /// passed its quit-step limit and still runs (`QuitSaveSteps`).
    func stopSavingForTermination() {
        recordSaver.geometryTimer.cancel()
        isTerminating = true
        membershipObservation?.cancel()
    }

    /// Copies each open window's frame and display into the registry.
    func captureGeometry() {
        for controller in controllers {
            guard let window = controller.window, !window.styleMask.contains(.fullScreen) else { continue }
            let display = WindowPlacementFallback.screen(for: window.frame, preferred: window.screen).flatMap(WindowPlacementFallback.displayID(of:))
            registry.apply { registry in
                registry.setGeometry(controller.state.id, frame: window.frame, display: display)
                return WindowRegistry.Changes()
            }
        }
    }

    // MARK: Workspace hibernation (plans/cmux-next/workspace-hibernation-DESIGN.md)

    /// Workspaces some window keeps mounted off screen.
    var parkedWorkspaceIDs: Set<String> { Set(controllers.flatMap(\.parked.keys)) }

    /// Workspaces shown in a window: its content, the one under a top page, and `sidebar.multiView` companions.
    var shownWorkspaceIDs: Set<String> {
        controllers.reduce(into: Set<String>()) { shown, window in
            if let id = window.content?.workspace.id { shown.insert(id) }
            if let id = window.state.workspaceID { shown.insert(id) }
            shown.formUnion(window.state.viewSet?.ids ?? [])
            if LayoutTunables.dockedWorkspaces.value {
                shown.formUnion(window.state.docks.visible.map(\.workspace))
                if let stage = window.state.stageWorkspaceID { shown.insert(stage) }
            }
        }
    }

    /// Every workspace this app holds memory for (mounted in a window, or a tab `holdsMemory` says
    /// holds a surface or page), with what keeps it awake.
    func hibernationResidents(in stores: [DaemonStore], holdsMemory: (String) -> Bool) -> [WorkspaceHibernationResident] {
        let mounted = parkedWorkspaceIDs, hidden = hiddenSpaceTest()
        return WorkspaceActivityFacts.all(in: stores) { workspace, tabs in mounted.contains(workspace.id) || tabs.contains { holdsMemory($0.id) } }
            .map { WorkspaceHibernationResident(workspace: $0.workspace, lastActivity: $0.lastActivity, pinned: $0.pinned,
                                                running: $0.running, needsAttention: $0.needsAttention, inHiddenSpace: hidden($0.workspace)) }
    }

    /// Workspace `id` hibernated: every window unmounts its parked content.
    func releaseParked(_ id: String) { for window in controllers { window.releaseParked(id) } }
}
