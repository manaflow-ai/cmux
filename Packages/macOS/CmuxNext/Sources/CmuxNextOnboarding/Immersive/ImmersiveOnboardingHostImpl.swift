public import AppKit
import CmuxNextSettings
import Foundation

/// Orchestrates live cmux workspaces, panes, settings neutralization, and demo choreography for
/// `ImmersiveOnboardingController` through the narrow `ImmersiveOnboardingAppAdapter` seam.
@MainActor
public final class ImmersiveOnboardingHostImpl: ImmersiveOnboardingHost {
    let adapter: any ImmersiveOnboardingAppAdapter
    let opticalRegistry: OpticalScalerRegistry
    let defaults: UserDefaults
    var hiddenNewTabViews: [ObjectIdentifier: NSView] = [:]
    var hideComposerTask: Task<Void, Never>?

    /// The workspaces this walk made, also kept in ``demoWorkspacesKey`` so a walk cut short by a quit or crash
    /// is cleaned up by the next one. Only these are ever closed: a person's own workspace, even one named
    /// `~` or `webapp` like a demo, is never swept (the walk now opens over an upgrader's real work).
    var createdWorkspaceIDs: [String] = [] {
        didSet { defaults.set(createdWorkspaceIDs, forKey: Self.demoWorkspacesKey) }
    }
    public static let demoWorkspacesKey = "onboarding.immersive.demoWorkspaceIDs"
    var workspaceIDByName: [String: String] = [:]
    var originalWorkspaceID: String?
    var didSplitBrowserForTour = false
    var didSplitTerminalForTour = false
    var didSendTerminalWelcome = false
    var didOpenComputerUseTab = false
    var didSetupCheckoutApiLayout = false
    var didSendCheckoutApiTerminal = false
    var splashPreStaged = false
    var beat1ReplayStartedDuringZoom = false
    var didOpenTerminalForWorkStylePreview = false
    var hasAppliedTourDemoSettings = false
    var savedTourSettings: SettingsFileValues?
    var didHideSidebarBeforeTour = false
    var allowingInternalAction = false
    var tourBrowserTabID: String?
    var tourBrowserSurface: String?

    var cursorSession = "cmux"
    var cursorTask: Task<Void, Never>?
    var computerUseTask: Task<Void, Never>?
    var replayTask: Task<Void, Never>?
    var jumpWatchTask: Task<Void, Never>?
    var shortcutTask: Task<Void, Never>?
    var urlWatchTask: Task<Void, Never>?
    var scrubTask: Task<Void, Never>?
    var tourSettingsTask: Task<Void, Never>?
    var apiConfirmTask: Task<String?, Never>?
    var docsConfirmTask: Task<String?, Never>?
    var beat1PrewarmTask: Task<Void, Never>?
    var scrubBeat1Prepared = false
    var scrubDesiredPhase: Int = -1
    var personalizeComposerHidden = false

    public init(adapter: any ImmersiveOnboardingAppAdapter, opticalRegistry: OpticalScalerRegistry, defaults: UserDefaults = .standard) {
        self.adapter = adapter
        self.opticalRegistry = opticalRegistry
        self.defaults = defaults
    }

    public func realAppWindow() -> NSWindow? {
        adapter.realAppWindow()
    }

    public func sidebarWidth() -> CGFloat {
        adapter.sidebarWidth()
    }

    public func splashSidebarMetrics() -> SplashSidebarMetrics? {
        guard let data = adapter.splashSidebarMetricsData() else { return nil }
        return try? JSONDecoder().decode(SplashSidebarMetrics.self, from: data)
    }

    func ensureSidebarVisible() {
        if adapter.isSidebarHidden() {
            didHideSidebarBeforeTour = true
        }
        adapter.setSidebarVisible(true, animated: false)
    }

    public func beat4TargetRowRectInWindow() -> NSRect? {
        guard let apiID = workspaceIDByName["checkout-api"] else { return nil }
        return adapter.beat4TargetRowRectInWindow(workspaceID: apiID)
    }

    public func makeOnboardingModel() -> OnboardingModel {
        adapter.makeOnboardingModel()
    }

    public func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage? {
        adapter.agentIcon(agent, side: side)
    }

    public func probeClassicImport() async -> ImmersiveClassicImportAvailability {
        await adapter.probeClassicImport()
    }

    public func runClassicImport(progress: @escaping @MainActor (Double) -> Void) async -> ImmersiveClassicImportResult {
        // Restore any neutralized tour demo settings before Classic settings are merged, so exiting
        // onboarding later cannot overwrite newly imported Classic settings with the pre-Splash snapshot.
        if hasAppliedTourDemoSettings {
            await restoreTourDemoSettings()
        }
        let result = await adapter.runClassicImport(progress: progress)
        if case .imported(let workspaces, _, _) = result, workspaces > 0 {
            // Keep the newly imported & revealed classic workspace active on exit instead of jumping back.
            originalWorkspaceID = nil
        }
        return result
    }

    public func stopTourDemos() {
        stopCursorDemo()
        computerUseTask?.cancel()
        computerUseTask = nil
        replayTask?.cancel()
        replayTask = nil
        jumpWatchTask?.cancel()
        jumpWatchTask = nil
        shortcutTask?.cancel()
        shortcutTask = nil
        urlWatchTask?.cancel()
        urlWatchTask = nil
        scrubTask?.cancel()
        scrubTask = nil
        scrubBeat1Prepared = false
        scrubDesiredPhase = -1
    }

    public func setPersonalizeBackgroundComposerHidden(_ hidden: Bool) {
        personalizeComposerHidden = hidden
        hideComposerTask?.cancel()
        hideComposerTask = nil
        if !hidden {
            for view in hiddenNewTabViews.values { view.alphaValue = 1 }
            hiddenNewTabViews.removeAll()
            return
        }
        let hideNow: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            for view in self.adapter.allAgentPaneViews() {
                view.alphaValue = 0
                self.hiddenNewTabViews[ObjectIdentifier(view)] = view
            }
        }
        hideNow()
        hideComposerTask = Task { [weak self] in
            for delay in [80, 220, 480] {
                await OnboardingClock.pause(milliseconds: delay, reason: "hide-composer")
                guard let self, !Task.isCancelled, self.personalizeComposerHidden else { return }
                hideNow()
            }
        }
    }

    // MARK: - Atomic Cleanup (Zero Leftover Demo Workspaces)

    public func cleanupTourWorkspaces() async {
        stopCursorDemo()
        computerUseTask?.cancel()
        computerUseTask = nil
        replayTask?.cancel()
        replayTask = nil
        jumpWatchTask?.cancel()
        jumpWatchTask = nil
        shortcutTask?.cancel()
        shortcutTask = nil
        urlWatchTask?.cancel()
        urlWatchTask = nil
        scrubTask?.cancel()
        scrubTask = nil
        apiConfirmTask?.cancel()
        apiConfirmTask = nil
        docsConfirmTask?.cancel()
        docsConfirmTask = nil
        beat1PrewarmTask?.cancel()
        beat1PrewarmTask = nil
        scrubBeat1Prepared = false
        scrubDesiredPhase = -1
        didSplitBrowserForTour = false
        didSplitTerminalForTour = false
        didSendTerminalWelcome = false
        didOpenComputerUseTab = false
        didSetupCheckoutApiLayout = false
        didSendCheckoutApiTerminal = false
        splashPreStaged = false
        beat1ReplayStartedDuringZoom = false
        tourBrowserTabID = nil
        tourBrowserSurface = nil

        if let original = originalWorkspaceID,
           adapter.workspaceExists(original) {
            await selectWorkspaceAndWait(original)
        }

        await sweepExistingDemoWorkspaces()

        createdWorkspaceIDs.removeAll()
        workspaceIDByName.removeAll()
        originalWorkspaceID = nil
        clearTourSidebarFilter()
        adapter.setNewTabPrewarm(count: nil)
        if didHideSidebarBeforeTour, !adapter.isSidebarHidden() {
            didHideSidebarBeforeTour = false
            adapter.setSidebarVisible(false, animated: false)
        } else {
            didHideSidebarBeforeTour = false
        }
        await restoreTourDemoSettings()
        adapter.tidyOnboardingTabs()
    }

    public func prepareWindowForOnboardingExit(completed: Bool) async {
        setPersonalizeBackgroundComposerHidden(false)
        await cleanupTourWorkspaces()
        clearTourSidebarFilter()
        adapter.setNewTabPrewarm(count: nil)
        if hasAppliedTourDemoSettings {
            await restoreTourDemoSettings()
        }
        if completed {
            adapter.tidyOnboardingTabs()
        }
    }

    public func onboardingDidFinish(completed: Bool) {
        setPersonalizeBackgroundComposerHidden(false)
        clearTourSidebarFilter()
        adapter.setNewTabPrewarm(count: nil)
        if hasAppliedTourDemoSettings {
            Task { [weak self] in
                await self?.restoreTourDemoSettings()
            }
        }
        setOnboardingActionLock(active: false, allowedActionIDs: [], onBlockedAction: nil)
        adapter.notifyOnboardingFinished(completed: completed)
    }

    // MARK: - Demo Settings & Sidebar Filter & Action Lock

    func startTourDemoSettingsIfNeeded() {
        guard tourSettingsTask == nil, !hasAppliedTourDemoSettings else { return }
        hasAppliedTourDemoSettings = true
        tourSettingsTask = Task { [weak self] in
            guard let self else { return }
            let snapshot = await self.adapter.readAndResetDemoSettings(paths: ImmersiveDemoContent.tourDemoResetPaths)
            if let snapshot, self.savedTourSettings == nil {
                self.savedTourSettings = snapshot
            }
        }
    }

    func applyTourDemoSettings() async {
        startTourDemoSettingsIfNeeded()
        await tourSettingsTask?.value
    }

    func restoreTourDemoSettings() async {
        tourSettingsTask?.cancel()
        tourSettingsTask = nil
        guard hasAppliedTourDemoSettings else { return }
        hasAppliedTourDemoSettings = false
        let snapshot = savedTourSettings
        savedTourSettings = nil
        if let snapshot {
            await adapter.restoreDemoSettings(snapshot)
        }
    }

    func applyTourSidebarFilter(showSplashShowcase: Bool = false) {
        let summaries = adapter.allWorkspaceSummaries()
        var demoIDs = Set<String>()
        var seenNames = Set<String>()
        let insertUnique: (String) -> Void = { id in
            let displayName = summaries.first(where: { $0.id == id })?.displayName
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let displayName, !displayName.isEmpty {
                guard seenNames.insert(displayName).inserted else { return }
            }
            demoIDs.insert(id)
        }
        let primaryKey = showSplashShowcase ? "webapp-showcase" : "webapp"
        if let id = workspaceIDByName[primaryKey] {
            insertUnique(id)
        } else if let fallback = workspaceIDByName["webapp"] ?? workspaceIDByName["webapp-showcase"] {
            insertUnique(fallback)
        }
        for key in ["webapp-bg", "docs-site", "checkout-api", "dashboard"] {
            if let id = workspaceIDByName[key] {
                insertUnique(id)
            }
        }
        guard !demoIDs.isEmpty else { return }
        adapter.setSidebarVisibleWorkspaceIDs(demoIDs)
    }

    func clearTourSidebarFilter() {
        adapter.setSidebarVisibleWorkspaceIDs(nil)
    }

    public func setOnboardingActionLock(
        active: Bool,
        allowedActionIDs: Set<String>,
        onBlockedAction: (@MainActor () -> Void)?
    ) {
        adapter.setActionLock(
            active: active,
            allowedActionIDs: allowedActionIDs,
            isInternalAllowed: { [weak self] in self?.allowingInternalAction == true },
            onBlocked: onBlockedAction
        )
    }

    @discardableResult
    func performInternalAction(
        _ id: String,
        paneTargetID: String? = nil,
        opensTerminal: Bool = false,
        urlArgument: String? = nil
    ) -> Bool {
        allowingInternalAction = true
        defer { allowingInternalAction = false }
        return adapter.performAppAction(
            id,
            paneTargetID: paneTargetID,
            opensTerminal: opensTerminal,
            urlArgument: urlArgument
        )
    }

    // MARK: - Workspace Lifecycle Helpers

    func waitForAppAndDaemon(maxAttempts: Int = 250, intervalMs: Int = 40) async -> Bool {
        for _ in 0..<maxAttempts {
            guard !Task.isCancelled else { return false }
            if adapter.isAppAndDaemonReady() {
                return true
            }
            await OnboardingClock.pause(milliseconds: intervalMs)
        }
        return false
    }

    func captureOriginalWorkspaceIfNeeded() {
        let recorded = Set(defaults.stringArray(forKey: Self.demoWorkspacesKey) ?? [])
        guard originalWorkspaceID == nil,
              let current = adapter.activeWorkspaceID(),
              !createdWorkspaceIDs.contains(current),
              !recorded.contains(current),
              adapter.workspaceExists(current) else {
            return
        }
        originalWorkspaceID = current
    }

    func ensureDemoWorkspace(
        name: String,
        storeKey: String? = nil,
        withAgentChat: Bool,
        opensNewTabPage: Bool = false,
        lockNameImmediately: Bool = true,
        command: String? = nil
    ) async -> String? {
        let mapKey = storeKey ?? name
        if let existingID = workspaceIDByName[mapKey], adapter.workspaceExists(existingID) {
            if lockNameImmediately {
                await adapter.lockWorkspaceDisplayName(id: existingID, name: name)
            }
            return existingID
        }
        guard let id = await adapter.createDemoWorkspace(
            name: name,
            withAgentChat: withAgentChat,
            opensNewTabPage: opensNewTabPage,
            command: command
        ) else {
            return nil
        }
        workspaceIDByName[mapKey] = id
        createdWorkspaceIDs.append(id)
        if lockNameImmediately {
            await adapter.lockWorkspaceDisplayName(id: id, name: name)
        }
        return id
    }

    func startQuietOptimisticWorkspace(
        name: String,
        storeKey: String? = nil,
        withAgentChat: Bool,
        opensNewTabPage: Bool,
        belowWorkspaceID: String?,
        hidePendingRow: Bool = false
    ) -> (id: String, confirmTask: Task<String?, Never>) {
        let mapKey = storeKey ?? name
        if let existingID = workspaceIDByName[mapKey], adapter.workspaceExists(existingID) {
            return (existingID, Task { existingID })
        }
        let started = adapter.startQuietOptimisticWorkspace(
            name: name,
            withAgentChat: withAgentChat,
            opensNewTabPage: opensNewTabPage,
            belowWorkspaceID: belowWorkspaceID,
            hidePendingRow: hidePendingRow
        )
        workspaceIDByName[mapKey] = started.id
        createdWorkspaceIDs.append(started.id)
        let confirm = started.confirm
        let task = Task<String?, Never> {
            await confirm()
        }
        return (started.id, task)
    }

    func sweepExistingDemoWorkspaces() async {
        let recorded = defaults.stringArray(forKey: Self.demoWorkspacesKey) ?? []
        let allIDs = Set(createdWorkspaceIDs + recorded)
        guard !allIDs.isEmpty else { return }
        guard adapter.isAppAndDaemonReady() else { return }
        let live = allIDs.filter { adapter.workspaceExists($0) }
        if !live.isEmpty {
            await adapter.closeWorkspaces(Array(live))
        }
        let remaining = allIDs.filter { adapter.workspaceExists($0) }
        createdWorkspaceIDs = Array(remaining)
    }

    func selectWorkspaceAndWait(_ workspaceID: String) async {
        for _ in 0..<50 {
            if adapter.workspaceExists(workspaceID) { break }
            await OnboardingClock.pause(milliseconds: 50)
        }
        adapter.selectWorkspace(workspaceID)
        for _ in 0..<30 {
            if adapter.mountedWorkspaceID() == workspaceID, adapter.focusedOrFirstPaneID() != nil {
                break
            }
            adapter.selectWorkspace(workspaceID)
            await OnboardingClock.pause(milliseconds: 40)
        }
    }

    func collapseExtraPanesLeavingAgentChat() async {
        guard adapter.mountedPaneCount() > 1,
              let keepPaneID = adapter.agentChatPaneID() ?? adapter.focusedOrFirstPaneID() else {
            return
        }
        adapter.collapseExtraPanes(keepingPaneID: keepPaneID)
        for _ in 0..<15 {
            if adapter.mountedPaneCount() <= 1 { break }
            await OnboardingClock.pause(milliseconds: 25)
        }
    }

    // MARK: - Sped-Up Real Conversation Replay

    func startChatReplay(scenario: String, targetPaneID: String? = nil) {
        replayTask?.cancel()
        replayTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.runChatReplayNow(scenario: scenario, targetPaneID: targetPaneID)
        }
    }

    @discardableResult
    func runChatReplayNow(scenario: String, targetPaneID: String? = nil) async -> Bool {
        let script = """
        if (window.cmuxAcpmuxDebug && typeof window.cmuxAcpmuxDebug.onboardingReplay === 'function') {
          window.cmuxAcpmuxDebug.onboardingReplay('\(scenario)');
          return 'ok';
        }
        return 'wait';
        """
        for _ in 0..<240 {
            guard !Task.isCancelled else { return false }
            if let res = await adapter.callAgentChatScript(script, arguments: [:], inPaneID: targetPaneID, timeoutMs: 400) as? String,
               res == "ok" {
                return true
            }
            await OnboardingClock.pause(milliseconds: 50)
        }
        return false
    }

    func runComposerScript(_ body: String, args: [String: Any]) async {
        _ = await adapter.callAgentChatScript(body, arguments: args, inPaneID: nil, timeoutMs: 400)
    }

    func clearComposerInActiveAgentPane() async {
        _ = await adapter.callAgentChatScript(
            "return Boolean(window.__cmuxOnbComposerClear && window.__cmuxOnbComposerClear());",
            arguments: [:],
            inPaneID: nil,
            timeoutMs: 400
        )
    }
}
