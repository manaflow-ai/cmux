import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentCursor
import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserImport
import CmuxNextCompat
import CmuxNextCookieImport
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextImportCards
import CmuxNextMacScreen
import CmuxNextOnboarding
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextTabs

/// `OnboardingServices` over the app for the tool window: the importer
/// (cookies and passwords into each profile's Chromium store) and the
/// Computer Use helper's grants.
@MainActor
final class AppOnboardingServices: OnboardingServices {
    unowned let owner: OnboardingService
    var services: AppServices { owner.services }

    init(owner: OnboardingService) {
        self.owner = owner
    }

    /// Folder grants: a browser's profiles are read only after the person picked its folder.
    private let folderAccess = BrowserFolderAccess()

    static let profileUpload = ProtectedProfileUpload(safariRead: { store in
        await MacScreenHelper.bundled()?.safariImportData(store)
    })
    private(set) var safariImportHelperURL: URL?

    /// None while `browser.import.enabled` is off: nothing reads another browser's folders.
    func detectBrowsers() async -> [BrowserSource] {
        guard services.browserImportEnabled else {
            safariImportHelperURL = nil
            return []
        }
        var sources = await folderAccess.detect()
        guard !Task.isCancelled else { return sources }
        guard let index = sources.firstIndex(where: { $0.browser == .safari && $0.needsFullDiskAccess }),
              let directory = sources[index].profiles.first?.path else {
            safariImportHelperURL = nil
            return sources
        }
        let access = await Self.safariAccess(at: directory)
        guard !Task.isCancelled else { return sources }
        safariImportHelperURL = access?.app
        if let access { sources[index].applySafariAccess(bookmarks: access.bookmarks, history: access.history) }
        return sources
    }
    @concurrent private static func safariAccess(at directory: URL) async -> (app: URL, bookmarks: Bool, history: Bool)? {
        await MacScreenHelper.bundled()?.safariImportAccess(for: directory)
    }

    func canReadSafari(at directory: URL) async -> Bool {
        guard services.browserImportEnabled, let helper = safariImportHelperURL,
              let access = await Self.safariAccess(at: directory), access.app == helper else { return false }
        return access.bookmarks || access.history
    }

    func browsersAwaitingAccess() async -> [ImportBrowser] { await folderAccess.awaiting() }
    func offerInstallImportAtLaunch() async { await ImportSuggestionsCenter.shared.offerInstallImportAtLaunch(byDefault: classicMigrationRunsAtLaunch) } // once: another cmux install's settings (`cmux import offer`), gated as the classic migration is
    func accessFolder(for browser: ImportBrowser) -> URL? { folderAccess.folder(browser) }
    func requestFolderAccess(for browser: ImportBrowser) async -> Bool { await folderAccess.request(browser) }

    func importPasswordsFromCSV(into profile: String?) { try? PasswordCSVFiles(services: services).chooseImport(profile: profile ?? BrowserProfileRecord.defaultID) }

    func runImport(_ plan: ImportPlan, progress: @escaping @MainActor (ImportProgress) -> Void) async throws -> ImportSummary {
        // One Keychain prompt per browser for cookies and passwords together; the keys go when the run ends.
        try await runImport(plan, keys: OneReadSafeStorage(SafeStorageKeys().live()), progress: progress)
    }

    /// The import run with the caller's Keychain reads, so a job of several plans (the import
    /// cards' one plan per profile) asks macOS once per browser rather than once per plan.
    func runImport(_ plan: ImportPlan, keys: any SafeStorageKeyProviding,
                   progress: @escaping @MainActor (ImportProgress) -> Void) async throws -> ImportSummary {
        // `browser.import.enabled` off: a window or card still on screen starts no run.
        guard services.browserImportEnabled else { throw BrowserImportTurnedOff(BrowserImportOfferStrings.turnedOff) }
        let destination = SavingImportDestination.app(services, bookmarks: services.importedBookmarkSink)
        let cef = services.cache.cef
        let cookies = CookieImporter(destination: ChromiumCookieDestination { writes, profile in try await cef.importCookies(writes, into: profile) },
                                     keys: keys)
        // Passwords only from profiles the user agreed to on the consent screen (the plan carries no others).
        var passwords: PasswordImporter?
        // Sign-ins saved with another password are held for the toast's Replace when this fork can replace them (API 20).
        var hold: PasswordConflictHold?
        if plan.items.contains(where: { $0.kinds.contains(.passwords) }), await cef.canImportPasswords() {
            hold = cef.canReplacePasswords ? PasswordConflictHold { rows, profile in try await cef.replacePasswords(rows, in: profile) } : nil
            passwords = PasswordImporter(keys: keys, destination: AppPasswordDestination(available: true, hold: hold) { rows, profile in
                try await cef.importPasswords(rows, into: profile)
            }, primaryPassword: { profile in await FirefoxPrimaryPassword.prompt(profile) })
        }
        let reader = services.browserDataReader
        let importer = BrowserImporter(reader: reader, provisioning: AppBrowserProfileProvisioning(profiles: services.browserProfiles), store: owner.importStore,
                                       cookies: cookies, passwords: passwords)
        let summary: ImportSummary
        let endAccess = folderAccess.access(plan)
        defer { endAccess() }
        do {
            summary = try await importer.run(plan, into: destination) { step in
                Task { @MainActor in progress(step) }
            }
        } catch {
            hold?.release()
            throw error
        }
        owner.browserImportOffer.importFinished(summary.counts)
        await owner.historySync.reconcile()
        ImportedTabsOpener.open(await ImportedExtensionsInstaller(reader: reader, folders: cef.importedExtensionFolders, load: cef.loadImportedUnpacked).workspaces(summary), services: services)
        if let engine = summary.searchEngine, let settings = services.settings,
           let choice = try? await reader.setting(engine, builtIn: BrowserSearchEngine.templates) {
            await BrowserOmnibarSetting.applyImported((choice.engine, choice.search, choice.suggest), in: settings)
        }
        // The app window, not the tool window: closing that with Done would take the offer with it.
        let windows = services.windows
        if let hold { BrowserImportConflictOffer.offer(hold) { windows.active?.window ?? NSApp.mainWindow } }
        return summary
    }

    func canImportPasswords() async -> Bool { await services.cache.cef.canImportPasswords() }

    func importTargets() async -> [ImportTargetChoice] { services.browserProfiles.ordered.map { ImportTargetChoice(id: $0.id, name: $0.name) } }
    func earlierImportTargets() async -> [String: String] { await owner.importStore.movedSources() }

    func openExternal(_ url: URL) { _ = NSWorkspace.shared.openInForeground(url) } // in front: onboarding steps aside for it
    // Banners picked: macOS asks now, through the banners' own center (a launch that never asks has none).
    func requestNotificationPermission() {
        if let center = try? services.notifications.desktop.permission() {
            Task { _ = try? await center.request() }
        }
    }
    func signInToCmux() { _ = services.registry.perform("palette.auth.signIn", invocation: ActionInvocation(origin: .user)) }
    func openBilling(plan: String?) { _ = services.registry.perform(plan == nil ? "billing.openPortal" : "palette.pro.upgrade", invocation: ActionInvocation(arguments: plan.map { ["plan": .string($0), "source": .string("onboarding")] } ?? [:], origin: .user)) }
    func importFromFiles(into profile: String?) { BrowserFileImport(services: services).run(profile: profile ?? BrowserProfileRecord.defaultID) }

    /// Computer Use Setup's grants (`ComputerUseSetup`, the same state the palette action and Settings show). The step
    /// shows whenever Computer Use may run: off, it says so and Allow turns it on. A DEBUG launch with
    /// `CMUX_NEXT_ONBOARDING_COMPUTER_USE=mock` gets grants `debug.onboarding grant` flips instead.
    var computerUsePermissions: (any ComputerUsePermissionSource)? { services.registry.disabledFeatures.contains(.computerUse) ? nil : computerUseSource }

    /// The first-run Agents step's harnesses (`OnboardingService.signInHarnesses`).
    var agentSignIns: (any AgentSignInSource)? { owner.signInHarnesses }

    private lazy var computerUseSource: any ComputerUsePermissionSource = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_NEXT_ONBOARDING_COMPUTER_USE"] == "mock" {
            // This build's cmux Remote, so the window and panel show its icon and name when it is embedded.
            let remote = ComputerUseRemoteBundle.embedded()?.appURL
            return MockComputerUsePermissionSource(helperAppURL: remote ?? URL(fileURLWithPath: "/Applications/cmux.app/Contents/Library/cmux Remote.app"))
        }
        #endif
        return AppComputerUsePermissionSource(setup: services.onboarding.computerUseSetup) { [weak services] in (services?.personInput.backsNow ?? false) || NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled }
    }()
}

extension OnboardingService: ImmersiveOnboardingAppAdapter {
    var daemonStore: DaemonStore { services.daemon.store }; var daemonConnection: DaemonConnection? { services.daemon.connection }; var settings: SettingsController? { services.settings }
    func sendDaemonNotification(_ label: String, _ work: @escaping @Sendable (isolated DaemonConnection) async throws -> Void) { services.daemon.send(label, work) }; func runOnOnboardingWorkspaceLane(_ work: @escaping @MainActor () async -> Void) async { _ = await WorkspaceLanes.shared.run(in: onboardingWindowID) { await work(); return nil }.value }
    func existingBrowserTab(_ tabID: String) -> (any BrowserTab)? { services.cache.existingBrowser(tabID)?.tab }
    func localBrowserTabIDs() -> [String] {
        // The live homepage stays in the background showcase. Only the current
        // workspace's tabs can satisfy the later "visit a website" step.
        guard let controller = activeOnboardingController() else { return [] }
        return mountedPaneIDs().flatMap { controller.state.localBrowserTabs[$0].map(\.id) }
    }
    func browserTabCurrentURL(_ tab: TabModel) -> String { services.browserProfiles.currentURL(of: tab) }
    func isStandInPane(_ paneID: PaneID) -> Bool { ProvisionalPane.isStandIn(paneID) }
    func paneHandle(id: String) -> PaneID? { paneController(id: id)?.pane.handle }
    func hasAgentChatView(forTabID tabID: String) -> Bool { services.agentTabs.existingView(tabID) != nil }
    func ensureAgentChatView(forTabID tabID: String) { _ = services.agentTabs.view(for: tabID) }
    func mountedPaneIDs() -> [String] { (activeOnboardingController()?.content?.panes.values.sorted { let a = $0.view.convert($0.view.bounds, to: nil), b = $1.view.convert($1.view.bounds, to: nil); return abs(a.minX - b.minX) > 1 ? a.minX < b.minX : (abs(a.maxY - b.maxY) > 1 ? a.maxY > b.maxY : $0.pane.id < $1.pane.id) }.map(\.pane.id)) ?? [] }
    func beginInstantCloseWorkspaces(_ ids: [String]) { for (owner, group) in Dictionary(grouping: ids, by: { services.windows.registry.value.owner(of: $0) ?? activeOnboardingController()?.state.id }) { _ = InstantClose.begin(group, in: owner, windows: services.windows) } }
    func reconcileWindowMembership() { services.windows.reconcileMembership() }
    var ownsDedicatedOnboardingWindow: Bool { immersiveDedicatedWindowID != nil }
    var onboardingWindowID: String? { immersiveDedicatedWindowID ?? activeOnboardingController()?.state.id }
    func dedicatedOnboardingWorkspaceIDs() -> [String] { var ids = Set<String>(); if let wid = immersiveDedicatedWindowID { ids.formUnion(services.windows.registry.value.window(wid)?.workspaceIDs ?? []); ids.formUnion(services.windows.claims.pending.compactMap { $0.value == wid ? $0.key : nil }) }; if let space = immersiveDedicatedSpaceID { ids.formUnion(services.machines.local.store.personal.pinnedRooms.values.flatMap { $0.compactMap { $0.value == space ? $0.key : nil } }) }; return Array(ids) }
    func tearDownDedicatedOnboardingWindow() async {
        let wid = immersiveDedicatedWindowID; let space = immersiveDedicatedSpaceID; immersiveDedicatedSpaceID = nil
        if let space { if let conn = services.machines.local.connection { _ = try? await conn.deleteProfile(space, moveTo: nil) }; services.windows.spaceInstances.assign(space, to: nil) }; if let wid { services.windows.behindWindows.remove(wid); services.windows.reconcileMembership(); if let c = services.windows.controller(for: wid) { services.windows.closeProgrammatically(c) } }
    }
    func ensureCleanBlankWorkspaceIfNeeded() async -> String? { guard let targetID = activeOnboardingController()?.state.id else { return nil }; return try? await services.windows.createWorkspace(WorkspaceSpawn(cwd: nil, newTabPage: true), into: targetID) }
    func restoreUserWindowAfterDedicatedExit() { let wid = immersiveDedicatedWindowID; if let c = services.windows.controllers.first(where: { $0.state.id != wid && $0.window === immersivePreviousUserWindow }) ?? services.windows.controllers.first(where: { $0.state.id != wid && !services.windows.isIncognito(window: $0.state.id) }) { services.windows.bringToFront(c); if let w = c.window, w.styleMask.contains(.miniaturizable) { w.standardWindowButton(.miniaturizeButton)?.isEnabled = true } } else { services.windows.reopenOrCreateWindow() } }
    private func activeOnboardingController() -> WindowController? { if let id = immersiveDedicatedWindowID { let c = services.windows.controller(for: id); immersivePinnedController = c; return c }; if let p = immersivePinnedController, services.windows.controllers.contains(where: { $0 === p }), !services.windows.isIncognito(window: p.state.id) { return p }; let chosen = services.windows.controllers.first { !services.windows.isIncognito(window: $0.state.id) } ?? services.windows.active ?? services.windows.controllers.first; immersivePinnedController = chosen; return chosen }
    private func paneController(id: String) -> PaneController? { activeOnboardingController()?.content?.panes.values.first { $0.pane.id == id } }
    private func activeAgentPaneView(inPaneID paneID: String?) -> AgentPaneView? { if let paneID { return paneController(id: paneID)?.currentTabKey.flatMap { services.agentTabs.existingView($0) } }; guard let ctrl = activeOnboardingController() else { return nil }; return ctrl.focusedPane?.currentTabKey.flatMap { services.agentTabs.existingView($0) } ?? ctrl.content?.panes.values.compactMap { $0.currentTabKey.flatMap { services.agentTabs.existingView($0) } }.first }
    func realAppWindow() -> NSWindow? { activeOnboardingController()?.window }
    func ensureOnboardingWindow() async -> NSWindow? { if let w = realAppWindow() { return w }; if !ownsDedicatedOnboardingWindow { services.windows.reopenOrCreateWindow(); return realAppWindow() }; _ = await createDemoWorkspace(name: "workspace-1", withAgentChat: false, opensNewTabPage: true, command: nil); return realAppWindow() }
    func isAppAndDaemonReady() -> Bool { guard (ownsDedicatedOnboardingWindow || realAppWindow() != nil), daemonConnection != nil else { return false }; switch services.windows.restorePhase { case .restored, .gaveUp: return true; case .waitingLaunch, .restoring: return false } }
    func focusRealWindow() { if let c = activeOnboardingController() { services.windows.bringToFront(c) } }
    func isSidebarHidden() -> Bool { activeOnboardingController().map { $0.sidebar.model.isHidden || $0.state.sidebarHidden } ?? false }
    func sidebarWidth() -> CGFloat { guard let c = activeOnboardingController() else { return Metrics.sidebarWidth }; let dx = c.root.contentHost.frame.minX; if !c.sidebar.model.isHidden, !c.state.sidebarHidden, dx > 40 { return dx }; let m = CGFloat(c.sidebar.model.width); let w = (m > 40 ? m : Metrics.sidebarWidth) + (CornerFlush.current.sidebarGap ?? Metrics.mainPaneGutter); return w > 40 ? w : Metrics.sidebarWidth }
    func splashSidebarMetricsData() -> Data? { guard let c = activeOnboardingController(), !c.sidebar.model.isHidden, !c.state.sidebarHidden else { return nil }; c.root.layoutSubtreeIfNeeded(); return c.sidebar.container.sidebarView.splashGeometryJSON(dividerX: c.root.contentHost.frame.minX, toggleFrame: c.root.sidebarToggleFrame, backFrame: c.root.historyButtonFrame(.back), forwardFrame: c.root.historyButtonFrame(.forward)) }
    func setSidebarVisible(_ visible: Bool, animated: Bool) { guard let c = activeOnboardingController() else { return }; let w = Double(c.sidebar.model.width) >= 160 ? Double(c.sidebar.model.width) : 222; if animated { c.sidebar.model.width = w; c.sidebar.model.presentation = visible ? .shown : .hidden; c.state.sidebarHidden = !visible; c.root.sidebarHidden = !visible; c.window?.layoutIfNeeded() } else { c.sidebar.restore(width: w, hidden: !visible); c.state.sidebarHidden = !visible; c.root.sidebarHidden = !visible; c.root.layoutSubtreeIfNeeded(); c.relayoutTopRowStrips() } }
    func beat4TargetRowRectInWindow(workspaceID: String) -> NSRect? { guard let c = activeOnboardingController(), !c.state.sidebarHidden, let win = c.window, let r = c.sidebar.container.sidebarView.rowFrameOnScreen(for: CmuxNextSidebar.WorkspaceID(workspaceID)) else { return nil }; return NSRect(x: r.minX - win.frame.minX, y: r.minY - win.frame.minY, width: r.width, height: r.height) }
    func setSidebarVisibleWorkspaceIDs(_ ids: Set<String>?, first: String?) {
        if let ids {
            activeOnboardingController()?.state.tourSidebar = TourSidebar(members: ids, first: first)
        } else {
            for controller in services.windows.controllers where controller.state.tourSidebar != nil {
                controller.state.tourSidebar = nil
            }
        }
    }
    func setNewTabPrewarm(count: Int?) { services.newTabSpares.setOnboardingPrewarm(count: count, in: count == nil ? nil : activeOnboardingController()?.window) }
    func makeOnboardingModel() -> OnboardingModel { OnboardingModel(services: AppOnboardingServices(owner: self), step: .makeItYours, choices: firstRunChoices) }
    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage? { signInHarnesses.agentIcon(agent, side: side) }
    func setActionLock(active: Bool, allowedActionIDs: Set<String>, isInternalAllowed: @escaping @MainActor () -> Bool, onBlocked: (@MainActor () -> Void)?) { let lockedCtrl = active ? activeOnboardingController() : nil; for c in services.windows.controllers { c.sidebar.model.isOnboardingLocked = (c === lockedCtrl) }; guard active else { services.registry.onboardingActionAllowed = nil; services.registry.onOnboardingActionRejected = nil; return }; let always: Set<String> = ["quit", "about", "copy", "paste", "cut", "selectAll", "undo", "redo"]; services.registry.onboardingActionAllowed = { id, _ in isInternalAllowed() || always.contains(id.rawValue) || allowedActionIDs.contains(id.rawValue) }; services.registry.onOnboardingActionRejected = { _, inv in if inv.origin == .user { onBlocked?() } } }
    func performAppAction(_ id: String, paneTargetID: String?, opensTerminal: Bool, urlArgument: String?) -> Bool { var inv = ActionInvocation(target: paneTargetID.map { ActionTargetRef(kind: .pane, id: $0) }, origin: .user); if opensTerminal { inv.opensTerminal = true }; if let urlArgument { inv.arguments["url"] = .string(urlArgument) }; return services.registry.perform(ActionID(rawValue: id), invocation: inv) }
    func notifyOnboardingFinished(completed: Bool) { immersiveOnboardingDidFinish(completed: completed) }
    func notifyPostOnboardingAgentsReady() { for c in services.windows.controllers { guard let panes = c.content?.panes.values else { continue }; for p in panes { for id in Set(p.pane.tabs.map(\.id) + [p.currentTabKey].compactMap(\.self)) { services.agentTabs.existingView(id)?.showPostOnboardingAgentsIfPending() } } } }
    func activeWorkspaceID() -> String? { activeOnboardingController()?.state.workspaceID }
    func isShowingTopPage() -> Bool { activeOnboardingController()?.state.page != nil }
    func workspaceExists(_ id: String) -> Bool { services.machines.workspace(id: id) != nil }
    private func prepareDedicatedOnboardingWindow() async {
        guard let wid = immersiveDedicatedWindowID else { return }; if services.windows.controller(for: wid) == nil { services.windows.behindWindows.insert(wid); if let frame = immersiveController?.initialDedicatedWindowFrame() { services.windows.pendingFrames[wid] = frame } }; let local = services.machines.local; guard local.supports(DaemonCapability.profiles.rawValue), let conn = local.connection else { return }
        let space = immersiveDedicatedSpaceID ?? ProfileID.generate(); immersiveDedicatedSpaceID = space; services.windows.spaceInstances.assign(space, to: "onboarding-\(wid)"); if local.store.profile(space) == nil, (try? await conn.createProfile(name: "Space 1", id: space, color: nil, icon: nil, browserProfileID: nil)) != nil { await local.store.mirrored(profile: space) }; if services.windows.states[wid]?.profileID != space { services.windows.state(for: wid).enterProfile(space) }
    }
    func createDemoWorkspace(key: WorkspaceKey, name: String, withAgentChat: Bool, opensNewTabPage: Bool, command: String?) async -> String? { await prepareDedicatedOnboardingWindow(); guard let targetID = immersiveDedicatedWindowID ?? activeOnboardingController()?.state.id else { return nil }; var spawn = WorkspaceSpawn(cwd: nil, name: name, command: command, newTabPage: opensNewTabPage, key: key); if withAgentChat { spawn.firstChat = AgentPaneSeed() }; return try? await services.windows.createWorkspace(spawn, into: targetID) }
    func createDemoWorkspace(name: String, withAgentChat: Bool, opensNewTabPage: Bool, command: String?) async -> String? { await createDemoWorkspace(key: .generate(), name: name, withAgentChat: withAgentChat, opensNewTabPage: opensNewTabPage, command: command) }
    func startQuietOptimisticWorkspace(name: String, withAgentChat: Bool, opensNewTabPage: Bool, belowWorkspaceID: String?, hidePendingRow: Bool) -> (id: String, confirm: @MainActor () async -> String?) { let key = WorkspaceKey.generate(); guard let targetID = immersiveDedicatedWindowID ?? activeOnboardingController()?.state.id else { return (key.rawValue, { nil }) }; var spawn = WorkspaceSpawn(cwd: nil, name: name, newTabPage: opensNewTabPage, key: key); if withAgentChat { spawn.firstChat = AgentPaneSeed() }; spawn.slot = belowWorkspaceID.map { .below($0) } ?? .top(anchor: nil); let confirm = ActionRunScope.carrying(ActionRunScope(origin: .user, allowsViewChange: false)) { services.windows.startWorkspace(spawn, into: targetID) }; if hidePendingRow { PendingWorkspaceRows.shared.remove(key.rawValue) }; return (key.rawValue, { try? await confirm() }) }
    func selectWorkspace(_ id: String) { guard let c = activeOnboardingController() else { return }; c.state.showWorkspace(id, keepsCreation: false, keepsPage: false); services.windows.select(id, in: c.state); c.showWorkspace(requested: id) }
    func mountedWorkspaceID() -> String? { activeOnboardingController()?.content?.workspace.id }
    func focusedOrFirstPaneID() -> String? { (activeOnboardingController()?.focusedPane ?? activeOnboardingController()?.content?.panes.values.first)?.pane.id }
    func agentChatPaneID() -> String? { guard let panes = activeOnboardingController()?.content?.panes.values else { return nil }; let ordered = panes.sorted { let a = $0.view.convert($0.view.bounds, to: nil), b = $1.view.convert($1.view.bounds, to: nil); return abs(a.minX - b.minX) > 1 ? a.minX < b.minX : $0.pane.id < $1.pane.id }; return (ordered.first { $0.currentTabKey.map { !services.agentTabs.isNewTabPage($0) && services.agentTabs.existingView($0) != nil } == true } ?? ordered.first { $0.currentTabKey.flatMap { services.agentTabs.existingView($0) } != nil })?.pane.id }
    func focusPane(_ paneID: String, refreshAttention: Bool) { activeOnboardingController()?.content?.focus.send(.focusPane(paneID, source: .intent)); if refreshAttention { activeOnboardingController()?.content?.refreshAttention() } }
    func promoteCurrentNewTabToChat() { guard let c = activeOnboardingController(), let k = (c.focusedPane ?? c.content?.panes.values.first)?.currentTabKey, services.agentTabs.isNewTabPage(k) else { return }; services.agentTabs.promoteNewTabToChat(k) }
    private func targetPane(_ paneID: String?) -> PaneController? { if let paneID { return paneController(id: paneID) }; return activeOnboardingController()?.focusedPane ?? activeOnboardingController()?.content?.panes.values.first }
    func paneTabInfos(inPaneID paneID: String?) -> (tabs: [(id: String, isPTY: Bool, isNewTab: Bool, isSettings: Bool)], pageTabIDs: [(id: String, isSettings: Bool)], selectedID: String?) { guard let p = targetPane(paneID) else { return ([], [], nil) }; let isSettingsPage: (String) -> Bool = { self.services.pages.page(ofTab: $0) == .settings || self.services.pages.page(ofTab: $0) == .debugSettings }; let tabs = p.pane.tabs.map { ($0.id, $0.kind == .pty, services.agentTabs.isNewTabPage($0.id), isSettingsPage($0.id) || $0.page == InternalPageID.settings.rawValue || $0.page == InternalPageID.debugSettings.rawValue) }; return (tabs, services.pages.tabIDs(in: p.paneKey).map { ($0, isSettingsPage($0)) }, p.selectedTab?.id) }
    func selectTab(_ id: String, inPaneID paneID: String?) { targetPane(paneID)?.select(StripTabID(id)) }
    func closeTabs(_ ids: [String], inPaneID paneID: String?) { targetPane(paneID)?.close(ids.map { StripTabID($0) }) }
    func openNewTabPage(inPaneID paneID: String?, reusingShown: Bool) { if let p = targetPane(paneID) { NewTabPage.open(in: p, seed: nil, reusingShown: reusingShown) } }
    func allAgentPaneViews() -> [NSView] { guard let panes = activeOnboardingController()?.content?.panes.values else { return [] }; return panes.flatMap { p in Set(p.pane.tabs.map(\.id) + [p.currentTabKey].compactMap(\.self)).compactMap { services.agentTabs.existingView($0) } } }
    func agentChatViewportRectInWindow(inPaneID paneID: String?) -> NSRect? { guard let v = activeAgentPaneView(inPaneID: paneID), let win = v.window, win === realAppWindow() else { return nil }; let target = v.focusTarget; guard target.window === win, target.bounds.width > 10, target.bounds.height > 10 else { return nil }; let screenRect = win.convertToScreen(target.convert(target.bounds, to: nil)); return NSRect(x: screenRect.minX - win.frame.minX, y: screenRect.minY - win.frame.minY, width: screenRect.width, height: screenRect.height) }
    func openAgentTab(inPaneID paneID: String) { paneController(id: paneID)?.openAgentTab(seed: AgentPaneSeedSource(AgentPaneSeed(cwd: nil, draft: "")), select: true) }
    func openTerminalTab(inPaneID paneID: String, typing command: String?) { paneController(id: paneID)?.newTerminalTab(cwd: nil, typing: command) }
    func isCurrentTabNewTabPage(inPaneID paneID: String) -> Bool { paneController(id: paneID)?.currentTabKey.map { services.agentTabs.isNewTabPage($0) } ?? false }
    func hasActiveAgentChatView() -> Bool { activeAgentPaneView(inPaneID: nil) != nil }
    func callAgentChatScript(_ script: String, arguments: [String: Any], inPaneID paneID: String?, timeoutMs: Int) async -> Any? { guard let v = activeAgentPaneView(inPaneID: paneID) else { return nil }; v.model.neverPooled = true; return try? await v.callPageScript(script, arguments: arguments, timeout: .milliseconds(timeoutMs)) }
    func openBrowserTab(inPaneID paneID: String, url: URL, splitRight: Bool, useWebKit: Bool, onSurface: @escaping @MainActor (String) -> Void) { guard let p = paneController(id: paneID) else { return }; let engine = useWebKit ? "webkit" : nil; if splitRight { _ = p.newBrowserTab(url: url, engine: engine, split: BrowserTabSplitRequest(direction: .right) { if let s = $0 { onSurface(String(s.rawValue)) } }) } else { _ = p.newBrowserTab(url: url, engine: engine, split: nil, then: { onSurface(String($0.rawValue)) }) } }
    func sendCursorStep(action: String, session: String, target: String, x: Double?, y: Double?) { guard let step = try? immersiveCursorDemo.step(action: action, session: session, target: target, x: x, y: y, zoom: 1.0, tMs: Date().timeIntervalSince1970 * 1000) else { return }; switch step { case let .input(event): AgentCursorWiring.publish(event, in: services); case let .lease(s, st): for c in services.windows.controllers { c.agentCursor.leaseDidChange(session: s, state: st) } } }
    func markCursorCompletedAndFadeOut(session: String) { for c in services.windows.controllers { c.agentCursor.stack?.host.cursorLayer(for: session)?.markCompletedAndFadeOut() } }
}
