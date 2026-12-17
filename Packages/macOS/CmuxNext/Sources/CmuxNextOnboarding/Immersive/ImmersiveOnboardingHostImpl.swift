public import AppKit
import CmuxNextDaemon
import CmuxNextPages
import CmuxNextSettings
import Foundation

/// Orchestrates live cmux workspaces, panes, settings neutralization, and demo choreography for
/// `ImmersiveOnboardingController` through the narrow `ImmersiveOnboardingAppAdapter` seam.
@MainActor
public final class ImmersiveOnboardingHostImpl: ImmersiveOnboardingHost {
    let adapter: any ImmersiveOnboardingAppAdapter
    let opticalRegistry: OpticalScalerRegistry
    let demoTracker: ImmersiveDemoWorkspaceTracker
    var hiddenNewTabViews: [ObjectIdentifier: NSView] = [:]
    var hideComposerTask: Task<Void, Never>?

    var createdWorkspaceIDs: [String] { get { demoTracker.createdWorkspaceIDs } set { demoTracker.createdWorkspaceIDs = newValue } }
    var workspaceIDByName: [String: String] = [:]
    var originalWorkspaceID: String?
    var didSplitBrowserForTour = false
    var didSplitTerminalForTour = false
    var didSendTerminalWelcome = false
    var didOpenComputerUseTab = false
    var didSetupCheckoutApiLayout = false; var beat4JumpRequested = false
    var didSendCheckoutApiTerminal = false
    var splashPreStaged = false
    var beat1ReplayStartedDuringZoom = false
    var didOpenTerminalForWorkStylePreview = false
    var hasAppliedTourDemoSettings = false
    var savedTourSettings: SettingsFileValues?
    /// The on-disk copy of `savedTourSettings`, so a walk cut off by a quit or an update still puts it back.
    let tourSettingsStore: ImmersiveTourSettingsStore
    let welcomeExit = ImmersiveWelcomeExit()
    var didHideSidebarBeforeTour = false
    var allowingInternalAction = false
    var tourBrowserTabID: String?
    var tourBrowserSurface: String?

    var cursorSession = "cmux"
    var isClosingForExit = false
    var cursorTask: Task<Void, Never>?
    var computerUseTask: Task<Void, Never>?
    var replayTask: Task<Void, Never>?
    var splashReplayTask: Task<Void, Never>?
    var apiReplayTask: Task<Void, Never>?
    var jumpWatchTask: Task<Void, Never>? { didSet { oldValue?.cancel() } } // a reassign (two overlapping runs) ends the last one
    var shortcutTask: Task<Void, Never>? { didSet { oldValue?.cancel() } } // a reassign (two overlapping runs) ends the last one
    var urlWatchTask: Task<Void, Never>? { didSet { oldValue?.cancel() } } // a reassign (two overlapping runs) ends the last one
    var tourSettingsTask: Task<Void, Never>?
    var restoreSettingsTask: Task<Void, Never>?
    var apiConfirmTask: Task<String?, Never>?
    var docsConfirmTask: Task<String?, Never>?
    var beat1PrewarmTask: Task<Void, Never>?
    var pendingWarmupWorkspaces: (apiID: String?, docsID: String?)?
    var personalizeComposerHidden = false

    public init(adapter: any ImmersiveOnboardingAppAdapter, opticalRegistry: OpticalScalerRegistry, defaults: UserDefaults = .standard) {
        self.adapter = adapter; self.opticalRegistry = opticalRegistry; self.demoTracker = ImmersiveDemoWorkspaceTracker(defaults: defaults)
        self.tourSettingsStore = ImmersiveTourSettingsStore(defaults: defaults)
    }

    public func realAppWindow() -> NSWindow? { adapter.realAppWindow() }
    public var ownsDedicatedOnboardingWindow: Bool { adapter.ownsDedicatedOnboardingWindow }
    public var onDedicatedWindowReady: (@MainActor () -> Void)?
    public var onNewMessageSpotlight: (@MainActor (NewMessageSpotlightCircle?) -> Void)?
    private var didNotifyDedicatedWindowReady = false

    public func restoreUserWindowAfterDedicatedExit() {
        adapter.restoreUserWindowAfterDedicatedExit()
    }

    public func notifyPostOnboardingAgentsReady() {
        adapter.notifyPostOnboardingAgentsReady()
    }

    public func sidebarWidth() -> CGFloat {
        adapter.sidebarWidth()
    }

    public func splashSidebarMetrics() -> SplashSidebarMetrics? {
        guard let data = adapter.splashSidebarMetricsData(),
              var metrics = SplashSidebarMetrics.decode(data) else {
            return nil
        }
        // Measure the real NSWindow's native macOS traffic-light coordinates directly so the
        // Splash overlay interpolates to 0.0 px parity with zero shift across crossfade.
        if let win = adapter.realAppWindow(),
           let closeBtn = win.standardWindowButton(.closeButton),
           let minBtn = win.standardWindowButton(.miniaturizeButton) {
            let closeRect = closeBtn.convert(closeBtn.bounds, to: nil)
            let minRect = minBtn.convert(minBtn.bounds, to: nil)
            let winH = win.frame.height
            let dotSize = Double(closeRect.width)
            let dotLeft = Double(closeRect.minX)
            let dotTop = Double(winH - closeRect.maxY)
            let dotGap = Double(minRect.minX - closeRect.maxX)
            if dotSize > 6 && dotSize < 24 && dotLeft >= 0 && dotTop >= 0 && dotGap > 2 && dotGap < 24 {
                metrics.trafficLightSize = dotSize
                metrics.trafficLightLeft = dotLeft
                metrics.trafficLightTop = dotTop
                metrics.trafficLightGap = dotGap
            }
        }
        return metrics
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

    public func probeClassicImport() async -> ImmersiveClassicImportAvailability { await ImmersiveWelcomeExit.probe(daemon: adapter.daemon) }
    public func requestAfterOnboarding(_ intent: ImmersiveExitIntent) { welcomeExit.request(intent, setup: adapter.firstRunSetup) }
    public func runClassicImport(progress: @escaping @MainActor (Double) -> Void) async -> ImmersiveClassicImportResult {
        await demoTracker.runClassicImport(adapter: adapter, restoreTourDemoSettingsIfNeeded: { if self.hasAppliedTourDemoSettings { await self.restoreTourDemoSettings() } },
                                           clearOriginalWorkspace: { self.originalWorkspaceID = nil }, progress: progress)
    }

    public func stopTourDemos() {
        stopCursorDemo()
        computerUseTask?.cancel()
        computerUseTask = nil
        replayTask?.cancel()
        replayTask = nil
        splashReplayTask?.cancel()
        splashReplayTask = nil
        apiReplayTask?.cancel()
        apiReplayTask = nil
        jumpWatchTask?.cancel()
        jumpWatchTask = nil; beat4JumpRequested = false
        shortcutTask?.cancel()
        shortcutTask = nil
        urlWatchTask?.cancel()
        urlWatchTask = nil
    }

    func isTrackedDemoWorkspace(_ id: String?) -> Bool {
        guard let id else { return false }
        if createdWorkspaceIDs.contains(id) || workspaceIDByName.values.contains(id) {
            return true
        }
        return adapter.ownsDedicatedOnboardingWindow && adapter.dedicatedOnboardingWorkspaceIDs().contains(id)
    }

    public func setPersonalizeBackgroundComposerHidden(_ hidden: Bool) {
        personalizeComposerHidden = hidden
        hideComposerTask?.cancel()
        hideComposerTask = nil
        if !hidden {
            var restored = Set<ObjectIdentifier>()
            for view in hiddenNewTabViews.values {
                view.alphaValue = 1
                PageWebView.syncChromiumVisibility(in: view)
                restored.insert(ObjectIdentifier(view))
            }
            hiddenNewTabViews.removeAll()
            for view in adapter.allAgentPaneViews() where restored.insert(ObjectIdentifier(view)).inserted {
                view.alphaValue = 1
                PageWebView.syncChromiumVisibility(in: view)
            }
            if let content = adapter.realAppWindow()?.contentView {
                PageWebView.syncChromiumVisibility(in: content)
            }
            return
        }
        let hideNow: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            for view in self.adapter.allAgentPaneViews() {
                view.alphaValue = 0
                PageWebView.syncChromiumVisibility(in: view)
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

    /// Prepares the real shared user settings + a clean preview workspace in the dedicated onboarding
    /// window before showing `Make cmux yours` (so changes override the shared settings file while
    /// keeping the user's own existing workspaces untouched).
    public func preparePersonalizeStage() async {
        guard !Task.isCancelled, !isClosingForExit else { return }
        guard await waitForAppAndDaemon(maxAttempts: 200, intervalMs: 25) else { return }
        guard !Task.isCancelled, !isClosingForExit else { return }
        await restoreTourDemoSettings()
        guard !Task.isCancelled, !isClosingForExit else { return }

        if adapter.ownsDedicatedOnboardingWindow {
            let previewID: String?
            if let existing = workspaceIDByName["personalize-preview"], adapter.workspaceExists(existing) {
                previewID = existing
            } else {
                previewID = await ensureDemoWorkspace(
                    name: "workspace-1",
                    storeKey: "personalize-preview",
                    withAgentChat: false,
                    opensNewTabPage: true,
                    lockNameImmediately: false
                )
            }
            if let previewID, !Task.isCancelled, !isClosingForExit {
                await waitForDedicatedWindowIfNeeded()
                guard !Task.isCancelled, !isClosingForExit else { return }
                let staleDemoIDs = Set(createdWorkspaceIDs + Array(workspaceIDByName.values) + adapter.dedicatedOnboardingWorkspaceIDs())
                    .filter { $0 != previewID }
                if !staleDemoIDs.isEmpty {
                    await adapter.closeWorkspaces(Array(staleDemoIDs))
                    let surviving = staleDemoIDs.filter { adapter.workspaceExists($0) }
                    createdWorkspaceIDs = Array(Set([previewID] + surviving))
                    workspaceIDByName = ["personalize-preview": previewID]
                }
                guard !Task.isCancelled, !isClosingForExit else { return }
                clearTourSidebarFilter()
                _ = await selectWorkspaceAndWait(previewID)
            }
        } else if workspaceIDByName.values.contains(where: { adapter.workspaceExists($0) }) {
            await cleanupTourWorkspaces(keepingDedicatedWindow: true)
        }
    }

    func waitForDedicatedWindowIfNeeded() async {
        guard adapter.ownsDedicatedOnboardingWindow else { return }
        for _ in 0..<80 {
            guard !Task.isCancelled, !isClosingForExit else { return }
            if adapter.realAppWindow() != nil {
                if !didNotifyDedicatedWindowReady {
                    didNotifyDedicatedWindowReady = true
                    onDedicatedWindowReady?()
                }
                return
            }
            await OnboardingClock.pause(milliseconds: 25)
        }
    }

    // MARK: - Atomic Cleanup (Zero Leftover Demo Workspaces)

    public func cleanupTourWorkspaces() async {
        await cleanupTourWorkspaces(keepingDedicatedWindow: false)
    }

    public func cleanupTourWorkspaces(keepingDedicatedWindow: Bool) async {
        stopTourDemos()
        apiConfirmTask?.cancel()
        apiConfirmTask = nil
        docsConfirmTask?.cancel()
        docsConfirmTask = nil
        beat1PrewarmTask?.cancel()
        beat1PrewarmTask = nil
        pendingWarmupWorkspaces = nil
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

        if keepingDedicatedWindow, adapter.ownsDedicatedOnboardingWindow, !isClosingForExit {
            var keepID = workspaceIDByName["personalize-preview"].flatMap { adapter.workspaceExists($0) ? $0 : nil }
            if keepID == nil {
                keepID = await ensureDemoWorkspace(
                    name: "workspace-1",
                    storeKey: "personalize-preview",
                    withAgentChat: false,
                    opensNewTabPage: true,
                    lockNameImmediately: false
                )
            }
            if let keepID, !isClosingForExit {
                await waitForDedicatedWindowIfNeeded()
                _ = await selectWorkspaceAndWait(keepID)
                let toClose = Set(createdWorkspaceIDs + Array(workspaceIDByName.values) + adapter.dedicatedOnboardingWorkspaceIDs())
                    .filter { $0 != keepID }
                if !toClose.isEmpty {
                    await adapter.closeWorkspaces(Array(toClose))
                }
                let surviving = toClose.filter { adapter.workspaceExists($0) }
                createdWorkspaceIDs = Array(Set([keepID] + surviving))
                workspaceIDByName = ["personalize-preview": keepID]
            }
            clearTourSidebarFilter()
            adapter.setNewTabPrewarm(count: nil)
            await restoreTourDemoSettings()
            return
        }

        let allDemoIDs = Set(createdWorkspaceIDs + Array(workspaceIDByName.values) + demoTracker.recordedIDs + adapter.dedicatedOnboardingWorkspaceIDs())
        if !adapter.ownsDedicatedOnboardingWindow {
            let cleanTarget: String?
            if let original = originalWorkspaceID,
               !allDemoIDs.contains(original),
               adapter.workspaceExists(original) {
                cleanTarget = original
            } else if let existingClean = adapter.allWorkspaceSummaries().first(where: { !allDemoIDs.contains($0.id) })?.id {
                cleanTarget = existingClean
            } else {
                cleanTarget = await adapter.ensureCleanBlankWorkspaceIfNeeded()
            }
            if let cleanTarget {
                _ = await selectWorkspaceAndWait(cleanTarget, allowDuringExit: true)
            }
        }

        await sweepExistingDemoWorkspaces(extraIDs: Array(workspaceIDByName.values))

        workspaceIDByName.removeAll()
        originalWorkspaceID = nil
        clearTourSidebarFilter()
        adapter.setNewTabPrewarm(count: nil)
        if !adapter.ownsDedicatedOnboardingWindow {
            if didHideSidebarBeforeTour, !adapter.isSidebarHidden() {
                didHideSidebarBeforeTour = false
                adapter.setSidebarVisible(false, animated: false)
            } else {
                didHideSidebarBeforeTour = false
            }
        } else {
            didHideSidebarBeforeTour = false
        }
        await restoreTourDemoSettings()
        if !adapter.ownsDedicatedOnboardingWindow {
            adapter.tidyOnboardingTabs()
        }
    }

    public func prepareWindowForOnboardingExit(completed: Bool) async {
        isClosingForExit = true
        setPersonalizeBackgroundComposerHidden(false)
        await cleanupTourWorkspaces(keepingDedicatedWindow: false)
        if adapter.ownsDedicatedOnboardingWindow {
            await adapter.tearDownDedicatedOnboardingWindow()
        }
        clearTourSidebarFilter()
        adapter.setNewTabPrewarm(count: nil)
        if hasAppliedTourDemoSettings {
            await restoreTourDemoSettings()
        }
        if completed, !adapter.ownsDedicatedOnboardingWindow {
            adapter.tidyOnboardingTabs()
        }
    }

    public func onboardingDidFinish(completed: Bool) {
        isClosingForExit = true
        stopTourDemos()
        apiConfirmTask?.cancel(); apiConfirmTask = nil
        docsConfirmTask?.cancel(); docsConfirmTask = nil
        beat1PrewarmTask?.cancel(); beat1PrewarmTask = nil
        setPersonalizeBackgroundComposerHidden(false)
        clearTourSidebarFilter()
        adapter.setNewTabPrewarm(count: nil)
        // The settings the Tour cleared come back; then the welcome's Import from cmux Classic or Skip to Terminal runs.
        Task { [weak self] in // task-owner: one-shot exit: restore, then the welcome's choice
            guard let self else { return }
            await self.welcomeExit.run(adapter: self.adapter, store: self.tourSettingsStore) { await self.restoreTourDemoSettings() }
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
            let snapshot = await self.adapter.readAndResetDemoSettings(paths: ImmersiveDemoContent.tourDemoResetPaths,
                                                                       store: self.tourSettingsStore)
            if let snapshot, self.savedTourSettings == nil {
                self.savedTourSettings = snapshot
            }
        }
    }

    func applyTourDemoSettings() async {
        startTourDemoSettingsIfNeeded()
        await tourSettingsTask?.value
    }

    /// Puts the person's settings back. A clear still in flight is waited for, not cancelled: its write
    /// lands anyway, and a restore that ran before it would leave the person's settings cleared.
    func restoreTourDemoSettings() async {
        if let pendingRestore = restoreSettingsTask {
            await pendingRestore.value
            return
        }
        guard hasAppliedTourDemoSettings else { return }
        hasAppliedTourDemoSettings = false
        let inFlight = tourSettingsTask
        tourSettingsTask = nil
        let task = Task { [weak self] in
            await inFlight?.value
            guard let self else { return }
            let snapshot = self.savedTourSettings ?? self.tourSettingsStore.pending()
            self.savedTourSettings = nil
            if let snapshot {
                await self.adapter.restoreDemoSettings(snapshot, store: self.tourSettingsStore)
            }
        }
        restoreSettingsTask = task
        await task.value
        restoreSettingsTask = nil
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
            isInternalAllowed: { [weak self] in self?.allowingInternalAction == true || OnboardingWindowLock.allowsExternalWindowAction(featuredWindow: self?.adapter.realAppWindow()) },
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
            guard !Task.isCancelled, !isClosingForExit else { return false }
            if adapter.isAppAndDaemonReady() {
                return true
            }
            await OnboardingClock.pause(milliseconds: intervalMs)
        }
        return false
    }

    func captureOriginalWorkspaceIfNeeded() {
        guard !adapter.ownsDedicatedOnboardingWindow else { return }
        demoTracker.captureOriginalWorkspaceIfNeeded(originalWorkspaceID: &originalWorkspaceID, adapter: adapter)
    }

    func ensureDemoWorkspace(
        name: String,
        storeKey: String? = nil,
        withAgentChat: Bool,
        opensNewTabPage: Bool = false,
        lockNameImmediately: Bool = true,
        command: String? = nil
    ) async -> String? {
        guard !isClosingForExit, !Task.isCancelled else { return nil }
        let mapKey = storeKey ?? name
        if let existingID = workspaceIDByName[mapKey], adapter.workspaceExists(existingID) {
            if lockNameImmediately {
                await adapter.lockWorkspaceDisplayName(id: existingID, name: name)
            }
            return existingID
        }
        let key = WorkspaceKey.generate()
        if !createdWorkspaceIDs.contains(key.rawValue) {
            createdWorkspaceIDs.append(key.rawValue)
        }
        guard let id = await adapter.createDemoWorkspace(
            key: key,
            name: name,
            withAgentChat: withAgentChat,
            opensNewTabPage: opensNewTabPage,
            command: command
        ) else {
            if !adapter.workspaceExists(key.rawValue) {
                createdWorkspaceIDs.removeAll { $0 == key.rawValue }
            }
            return nil
        }
        if id != key.rawValue, !createdWorkspaceIDs.contains(id) {
            createdWorkspaceIDs.append(id)
        }
        if isClosingForExit || Task.isCancelled {
            await adapter.closeWorkspaces([id])
            if !adapter.workspaceExists(id) {
                createdWorkspaceIDs.removeAll { $0 == id || $0 == key.rawValue }
            }
            return nil
        }
        workspaceIDByName[mapKey] = id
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
        guard !isClosingForExit else {
            return (WorkspaceKey.generate().rawValue, Task { nil })
        }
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
        if !createdWorkspaceIDs.contains(started.id) {
            createdWorkspaceIDs.append(started.id)
        }
        let confirm = started.confirm
        let task = Task<String?, Never> {
            await confirm()
        }
        return (started.id, task)
    }

    func sweepExistingDemoWorkspaces(extraIDs: [String] = []) async {
        await demoTracker.sweepExistingDemoWorkspaces(adapter: adapter, extraIDs: extraIDs)
    }

    @discardableResult
    func selectWorkspaceAndWait(_ workspaceID: String, allowDuringExit: Bool = false) async -> Bool {
        for _ in 0..<50 {
            if !allowDuringExit && (Task.isCancelled || isClosingForExit) { return false }
            if adapter.workspaceExists(workspaceID) { break }
            await OnboardingClock.pause(milliseconds: 50)
        }
        if !allowDuringExit && (Task.isCancelled || isClosingForExit) { return false }
        adapter.selectWorkspace(workspaceID)
        for _ in 0..<30 {
            if !allowDuringExit && (Task.isCancelled || isClosingForExit) { return false }
            if adapter.mountedWorkspaceID() == workspaceID, adapter.focusedOrFirstPaneID() != nil {
                return true
            }
            adapter.selectWorkspace(workspaceID)
            await OnboardingClock.pause(milliseconds: 40)
        }
        return adapter.mountedWorkspaceID() == workspaceID && adapter.focusedOrFirstPaneID() != nil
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
    func runChatReplayNow(scenario: String, targetPaneID: String? = nil, maxAttempts: Int = 240) async -> Bool {
        let script = """
        if (window.cmuxAcpmuxDebug && typeof window.cmuxAcpmuxDebug.onboardingReplay === 'function') {
          window.cmuxAcpmuxDebug.onboardingReplay('\(scenario)');
          return 'ok';
        }
        return 'wait';
        """
        for _ in 0..<maxAttempts {
            guard !Task.isCancelled, !isClosingForExit else { return false }
            if isTrackedDemoWorkspace(adapter.mountedWorkspaceID()),
               let res = await adapter.callAgentChatScript(script, arguments: [:], inPaneID: targetPaneID, timeoutMs: 400) as? String,
               res == "ok" {
                return true
            }
            await OnboardingClock.pause(milliseconds: 50)
        }
        return false
    }

    func runComposerScript(_ body: String, args: [String: Any]) async {
        guard !Task.isCancelled, !isClosingForExit, isTrackedDemoWorkspace(adapter.mountedWorkspaceID()) else { return }
        _ = await adapter.callAgentChatScript(body, arguments: args, inPaneID: nil, timeoutMs: 400)
    }

    func clearComposerInActiveAgentPane() async {
        guard !isClosingForExit, isTrackedDemoWorkspace(adapter.mountedWorkspaceID()) else { return }
        _ = await adapter.callAgentChatScript(
            "return Boolean(window.__cmuxOnbComposerClear && window.__cmuxOnbComposerClear());",
            arguments: [:],
            inPaneID: nil,
            timeoutMs: 400
        )
    }
}
