public import AppKit
public import CmuxNextBrowser
public import CmuxNextDaemon
public import CmuxNextDaemonService
public import CmuxNextSettings

/// Lightweight value snapshot of a daemon workspace for onboarding orchestration.
public struct ImmersiveWorkspaceSummary: Sendable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

/// Lightweight browser tab match returned by the app adapter.
public struct ImmersiveBrowserMatch: Sendable {
    public let tabID: String
    public let surfaceID: String?

    public init(tabID: String, surfaceID: String?) {
        self.tabID = tabID
        self.surfaceID = surfaceID
    }
}

/// Lightweight browser load readiness state returned by the app adapter.
public struct ImmersiveBrowserLoadState: Sendable {
    public let hasEndedLoad: Bool
    public let isLoading: Bool

    public init(hasEndedLoad: Bool, isLoading: Bool) {
        self.hasEndedLoad = hasEndedLoad
        self.isLoading = isLoading
    }
}

/// Narrow app seam implemented by `OnboardingService` in `CmuxNextApp` so all immersive onboarding
/// orchestration lives in `CmuxNextOnboarding` without pulling app-target types into the package.
@MainActor
public protocol ImmersiveOnboardingAppAdapter: AnyObject, ImmersiveClassicImportCapable, ImmersiveDemoWorkspaceAdapter {
    var daemon: DaemonService { get }
    var settings: SettingsController? { get }
    func existingBrowserEntry(_ tabID: String) -> BrowserEntry?
    func localBrowserTabIDs() -> [String]
    func browserTabCurrentURL(_ tab: TabModel) -> String
    func isStandInPane(_ paneID: PaneID) -> Bool
    func paneHandle(id: String) -> PaneID?
    func hasAgentChatView(forTabID tabID: String) -> Bool
    func ensureAgentChatView(forTabID tabID: String)
    func mountedPaneIDs() -> [String]
    func beginInstantCloseWorkspaces(_ ids: [String])
    func reconcileWindowMembership()

    func realAppWindow() -> NSWindow?; func ensureOnboardingWindow() async -> NSWindow?
    var ownsDedicatedOnboardingWindow: Bool { get }
    var onboardingWindowID: String? { get }
    func dedicatedOnboardingWorkspaceIDs() -> [String]
    func tearDownDedicatedOnboardingWindow() async
    func ensureCleanBlankWorkspaceIfNeeded() async -> String?
    func restoreUserWindowAfterDedicatedExit()
    func focusRealWindow()
    func sidebarWidth() -> CGFloat
    func splashSidebarMetricsData() -> Data?
    func isSidebarHidden() -> Bool
    func setSidebarVisible(_ visible: Bool, animated: Bool)
    func beat4TargetRowRectInWindow(workspaceID: String) -> NSRect?
    func setSidebarVisibleWorkspaceIDs(_ ids: Set<String>?)
    func setNewTabPrewarm(count: Int?)

    func makeOnboardingModel() -> OnboardingModel
    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage?
    func setActionLock(
        active: Bool,
        allowedActionIDs: Set<String>,
        isInternalAllowed: @escaping @MainActor () -> Bool,
        onBlocked: (@MainActor () -> Void)?
    )
    @discardableResult
    func performAppAction(
        _ id: String,
        paneTargetID: String?,
        opensTerminal: Bool,
        urlArgument: String?
    ) -> Bool
    func notifyOnboardingFinished(completed: Bool)
    func notifyPostOnboardingAgentsReady()

    func activeWorkspaceID() -> String?
    func isShowingTopPage() -> Bool
    func workspaceExists(_ id: String) -> Bool
    func createDemoWorkspace(
        name: String,
        withAgentChat: Bool,
        opensNewTabPage: Bool,
        command: String?
    ) async -> String?
    func createDemoWorkspace(
        key: WorkspaceKey,
        name: String,
        withAgentChat: Bool,
        opensNewTabPage: Bool,
        command: String?
    ) async -> String?
    func startQuietOptimisticWorkspace(
        name: String,
        withAgentChat: Bool,
        opensNewTabPage: Bool,
        belowWorkspaceID: String?,
        hidePendingRow: Bool
    ) -> (id: String, confirm: @MainActor () async -> String?)
    func selectWorkspace(_ id: String)
    func mountedWorkspaceID() -> String?

    func focusedOrFirstPaneID() -> String?
    func agentChatPaneID() -> String?
    func focusPane(_ paneID: String, refreshAttention: Bool)
    func promoteCurrentNewTabToChat()
    func paneTabInfos(inPaneID paneID: String?) -> (tabs: [(id: String, isPTY: Bool, isNewTab: Bool, isSettings: Bool)], pageTabIDs: [(id: String, isSettings: Bool)], selectedID: String?)
    func selectTab(_ id: String, inPaneID paneID: String?)
    func closeTabs(_ ids: [String], inPaneID paneID: String?)
    func openNewTabPage(inPaneID paneID: String?, reusingShown: Bool)
    func allAgentPaneViews() -> [NSView]
    func agentChatViewportRectInWindow(inPaneID paneID: String?) -> NSRect?
    func openAgentTab(inPaneID paneID: String)
    func openTerminalTab(inPaneID paneID: String, typing command: String?)
    func isCurrentTabNewTabPage(inPaneID paneID: String) -> Bool
    func hasActiveAgentChatView() -> Bool
    func callAgentChatScript(_ script: String, arguments: [String: Any], inPaneID paneID: String?, timeoutMs: Int) async -> Any?

    func openBrowserTab(
        inPaneID paneID: String,
        url: URL,
        splitRight: Bool,
        useWebKit: Bool,
        onSurface: @escaping @MainActor (String) -> Void
    )

    func sendCursorStep(action: String, session: String, target: String, x: Double?, y: Double?)
    func markCursorCompletedAndFadeOut(session: String)
}

/// Exact `1.00x` window-local CSS geometry of the real macOS sidebar + titlebar toolbar band
/// captured from the live `NSWindow` so Splash's intro sidebar aligns at 0.0 px across densities.
public nonisolated struct SplashSidebarMetrics: Codable, Equatable, Sendable {
    public var dividerX: Double
    public var sidebarWidth: Double
    public var toggleCenterX: Double
    public var toggleCenterY: Double
    public var toggleSvgSize: Double
    public var backCenterX: Double
    public var backCenterY: Double
    public var forwardCenterX: Double
    public var forwardCenterY: Double
    public var arrowSvgSize: Double
    public var plusCenterX: Double
    public var plusCenterY: Double
    public var plusSvgSize: Double
    public var searchCenterX: Double
    public var searchCenterBottomY: Double
    public var searchSvgSize: Double
    public var avatarCenterX: Double
    public var avatarCenterBottomY: Double
    public var avatarDiameter: Double
    public var avatarInitial: String
    public var chiefRowTopY: Double
    public var chiefRowHeight: Double
    public var homeIconCenterX: Double
    public var homeIconCenterY: Double
    public var homeIconSvgSize: Double
    public var chiefTextX: Double
    public var webappRowTopY: Double
    public var rowHeight: Double
    public var rowGap: Double
    public var rowFillLeftX: Double
    public var rowFillWidth: Double
    public var rowCornerRadius: Double
    public var workspaceTextX: Double
    public var titleFontSize: Double
    public var titleFontFamily: String?
    public var trafficLightSize: Double?
    public var trafficLightLeft: Double?
    public var trafficLightTop: Double?
    public var trafficLightGap: Double?

    /// The metrics the sidebar sent as JSON, decoded by this nonisolated value type, not on the main
    /// actor; nil when `json` is not metrics.
    public init?(json: Data) {
        guard let metrics = try? JSONDecoder().decode(Self.self, from: json) else { return nil }
        self = metrics
    }

    public init(
        dividerX: Double,
        sidebarWidth: Double,
        toggleCenterX: Double,
        toggleCenterY: Double,
        toggleSvgSize: Double,
        backCenterX: Double,
        backCenterY: Double,
        forwardCenterX: Double,
        forwardCenterY: Double,
        arrowSvgSize: Double,
        plusCenterX: Double,
        plusCenterY: Double,
        plusSvgSize: Double,
        searchCenterX: Double,
        searchCenterBottomY: Double,
        searchSvgSize: Double,
        avatarCenterX: Double,
        avatarCenterBottomY: Double,
        avatarDiameter: Double,
        avatarInitial: String,
        chiefRowTopY: Double,
        chiefRowHeight: Double,
        homeIconCenterX: Double,
        homeIconCenterY: Double,
        homeIconSvgSize: Double,
        chiefTextX: Double,
        webappRowTopY: Double,
        rowHeight: Double,
        rowGap: Double,
        rowFillLeftX: Double,
        rowFillWidth: Double,
        rowCornerRadius: Double,
        workspaceTextX: Double,
        titleFontSize: Double,
        titleFontFamily: String?,
        trafficLightSize: Double? = nil,
        trafficLightLeft: Double? = nil,
        trafficLightTop: Double? = nil,
        trafficLightGap: Double? = nil
    ) {
        self.dividerX = dividerX
        self.sidebarWidth = sidebarWidth
        self.toggleCenterX = toggleCenterX
        self.toggleCenterY = toggleCenterY
        self.toggleSvgSize = toggleSvgSize
        self.backCenterX = backCenterX
        self.backCenterY = backCenterY
        self.forwardCenterX = forwardCenterX
        self.forwardCenterY = forwardCenterY
        self.arrowSvgSize = arrowSvgSize
        self.plusCenterX = plusCenterX
        self.plusCenterY = plusCenterY
        self.plusSvgSize = plusSvgSize
        self.searchCenterX = searchCenterX
        self.searchCenterBottomY = searchCenterBottomY
        self.searchSvgSize = searchSvgSize
        self.avatarCenterX = avatarCenterX
        self.avatarCenterBottomY = avatarCenterBottomY
        self.avatarDiameter = avatarDiameter
        self.avatarInitial = avatarInitial
        self.chiefRowTopY = chiefRowTopY
        self.chiefRowHeight = chiefRowHeight
        self.homeIconCenterX = homeIconCenterX
        self.homeIconCenterY = homeIconCenterY
        self.homeIconSvgSize = homeIconSvgSize
        self.chiefTextX = chiefTextX
        self.webappRowTopY = webappRowTopY
        self.rowHeight = rowHeight
        self.rowGap = rowGap
        self.rowFillLeftX = rowFillLeftX
        self.rowFillWidth = rowFillWidth
        self.rowCornerRadius = rowCornerRadius
        self.workspaceTextX = workspaceTextX
        self.titleFontSize = titleFontSize
        self.titleFontFamily = titleFontFamily
        self.trafficLightSize = trafficLightSize
        self.trafficLightLeft = trafficLightLeft
        self.trafficLightTop = trafficLightTop
        self.trafficLightGap = trafficLightGap
    }

    public static func decode(_ data: Data) -> SplashSidebarMetrics? {
        try? JSONDecoder().decode(Self.self, from: data)
    }
}

@MainActor
public extension ImmersiveOnboardingAppAdapter {
    func splashSidebarMetricsData() -> Data? { nil }; func ensureOnboardingWindow() async -> NSWindow? { realAppWindow() }
    func allWorkspaceSummaries() -> [ImmersiveWorkspaceSummary] {
        daemon.store.workspaces.map { ImmersiveWorkspaceSummary(id: $0.id, displayName: $0.displayName) }
    }

    var ownsDedicatedOnboardingWindow: Bool { false }
    var onboardingWindowID: String? { nil }
    func dedicatedOnboardingWorkspaceIDs() -> [String] { [] }
    func tearDownDedicatedOnboardingWindow() async {}
    func ensureCleanBlankWorkspaceIfNeeded() async -> String? { nil }
    func createDemoWorkspace(
        key: WorkspaceKey,
        name: String,
        withAgentChat: Bool,
        opensNewTabPage: Bool,
        command: String?
    ) async -> String? {
        await createDemoWorkspace(name: name, withAgentChat: withAgentChat, opensNewTabPage: opensNewTabPage, command: command)
    }
    func restoreUserWindowAfterDedicatedExit() {}
    func notifyPostOnboardingAgentsReady() {}
    func isAppAndDaemonReady() -> Bool { realAppWindow() != nil && daemon.connection != nil }
    func mountedPaneCount() -> Int { mountedPaneIDs().count }
    func firstOtherPaneID(excluding paneID: String) -> String? { mountedPaneIDs().first { $0 != paneID } }

    func lockWorkspaceDisplayName(id: String, name: String) async {
        guard let conn = daemon.connection else { return }
        var key: WorkspaceKey?
        for _ in 0..<25 {
            if let ws = daemon.store.workspaces.first(where: { $0.id == id }), !ws.isProvisional, let k = ws.key {
                key = k
                break
            }
            await OnboardingClock.pause(milliseconds: 40, reason: "lock-ws-name")
        }
        guard let key else { return }
        _ = try? await conn.renameWorkspace(key, to: name, source: .user)
        _ = try? await conn.setWorkspaceMetadata(key, title: .set(name))
    }

    func daemonPaneCount(inWorkspace workspaceID: String) -> Int {
        daemon.store.workspaces.first(where: { $0.id == workspaceID })?.screens.flatMap(\.panes).count ?? 0
    }

    func ptySurfaceIDs(inWorkspace workspaceID: String) -> [String] {
        daemon.store.workspaces.first(where: { $0.id == workspaceID })?
            .screens.flatMap(\.panes).flatMap(\.tabs)
            .filter { $0.kind == .pty }
            .map { String($0.surface.rawValue) } ?? []
    }

    func firstConfirmedNewPTY(inWorkspace workspaceID: String, excluding baseline: Set<String>) -> String? {
        daemon.store.workspaces.first(where: { $0.id == workspaceID })?
            .screens.flatMap(\.panes).flatMap(\.tabs)
            .first {
                $0.kind == .pty
                    && !baseline.contains(String($0.surface.rawValue))
                    && !isStandInPane(PaneID(rawValue: $0.surface.rawValue))
            }
            .map { String($0.surface.rawValue) }
    }

    func sendTerminalText(_ text: String, toSurface surfaceID: String) async {
        guard let raw = UInt64(surfaceID) else { return }
        _ = try? await daemon.connection?.send(SurfaceID(rawValue: raw), text: text)
    }

    func createDirectTerminalAndSplitDown(
        inWorkspace workspaceID: String,
        argv: [String],
        name: String,
        targetPaneID: String
    ) async -> String? {
        guard let conn = daemon.connection,
              let wsKey = daemon.store.workspaces.first(where: { $0.id == workspaceID })?.key,
              let handle = paneHandle(id: targetPaneID),
              let surface = (try? await conn.createTerminal(in: wsKey, argv: argv, name: name))?.surface else {
            return nil
        }
        _ = try? await conn.split(handle, direction: .down, movingTab: surface)
        return String(surface.rawValue)
    }

    func browserPaneID(inWorkspace workspaceID: String, matchingSurface surfaceID: String?) -> String? {
        daemon.store.workspaces.first(where: { $0.id == workspaceID })?
            .screens.flatMap(\.panes)
            .last { pane in
                pane.tabs.contains { $0.kind == .browser || (surfaceID != nil && String($0.surface.rawValue) == surfaceID) }
            }?.id
    }

    func findAnyBrowserTab(inWorkspace workspaceID: String) -> ImmersiveBrowserMatch? {
        if let tab = daemon.store.workspaces.first(where: { $0.id == workspaceID })?
            .screens.flatMap(\.panes).flatMap(\.tabs)
            .last(where: { $0.kind == .browser }) {
            return ImmersiveBrowserMatch(tabID: tab.id, surfaceID: String(tab.surface.rawValue))
        }
        return localBrowserTabIDs().last.map { ImmersiveBrowserMatch(tabID: $0, surfaceID: nil) }
    }

    func findBrowserTabWithRealWebsite(inWorkspace workspaceID: String) -> ImmersiveBrowserMatch? {
        func isReal(_ raw: String) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")),
                  let host = URL(string: trimmed)?.host, !host.isEmpty else {
                return false
            }
            return host != "newtab" && host != "blank"
        }
        if let tab = daemon.store.workspaces.first(where: { $0.id == workspaceID })?
            .screens.flatMap(\.panes).flatMap(\.tabs)
            .first(where: { $0.kind == .browser && isReal(browserTabCurrentURL($0)) }) {
            return ImmersiveBrowserMatch(tabID: tab.id, surfaceID: String(tab.surface.rawValue))
        }
        for id in localBrowserTabIDs() where existingBrowserEntry(id)?.tab.state.url.map({ isReal($0.absoluteString) }) == true {
            return ImmersiveBrowserMatch(tabID: id, surfaceID: nil)
        }
        return nil
    }

    func findBrowserTabID(forSurface surfaceID: String) -> String? {
        daemon.store.workspaces
            .flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
            .first(where: { String($0.surface.rawValue) == surfaceID })?.id
            ?? localBrowserTabIDs().last
    }

    func loadBrowserURL(_ url: URL, inTabID tabID: String, onlyIfNil: Bool) {
        guard let tab = existingBrowserEntry(tabID)?.tab else { return }
        if !onlyIfNil || tab.state.url == nil {
            tab.load(url)
        }
    }

    func browserLoadState(forTabID tabID: String) -> ImmersiveBrowserLoadState? {
        guard let state = existingBrowserEntry(tabID)?.tab.state else { return nil }
        return ImmersiveBrowserLoadState(hasEndedLoad: state.hasEndedLoad, isLoading: state.isLoading)
    }

    func evaluateBrowserPoint(_ script: String, inTabID tabID: String, xKey: String, yKey: String) async -> (Double, Double)? {
        guard let tab = existingBrowserEntry(tabID)?.tab,
              let val = try? await tab.evaluate(script, world: .page, gesture: .agent),
              case let .object(dict) = val,
              case let .number(x) = dict[xKey],
              case let .number(y) = dict[yKey] else {
            return nil
        }
        return (x, y)
    }

    func runBrowserScript(_ script: String, inTabID tabID: String) async {
        _ = try? await existingBrowserEntry(tabID)?.tab.evaluate(script, world: .page, gesture: .agent)
    }

    func sendDaemonNotification(inWorkspace workspaceID: String, title: String, body: String) {
        guard let tabs = daemon.store.workspaces.first(where: { $0.id == workspaceID })?
            .screens.flatMap(\.panes).flatMap(\.tabs) else {
            return
        }
        let surf = tabs.first(where: { $0.kind != .pty })?.surface
            ?? tabs.first(where: { hasAgentChatView(forTabID: $0.id) })?.surface
            ?? tabs.first?.surface
        daemon.send("immersive onboarding notification") {
            _ = try await $0.notify(title: title, body: body, level: .info, surface: surf, source: "agent")
        }
    }

    /// Reads the person's values at `paths`, keeps them on disk (`store`), then clears them for the demo.
    /// A snapshot an earlier walk left waiting (the app quit, crashed or updated mid-walk) is the
    /// person's own and wins over this read, which would only see that walk's cleared values. Nothing
    /// is cleared unless the snapshot is kept first.
    func readAndResetDemoSettings(paths: [[String]], store: ImmersiveTourSettingsStore) async -> SettingsFileValues? {
        guard let settings,
              let vals = try? await settings.fileValues(at: SettingsController.pathsWritten(by: paths)) else {
            return nil
        }
        let waiting = store.pending()
        let dirty = paths.filter { vals.values[$0] != nil || settings.snapshot.root.value(at: $0) != nil }
        guard !dirty.isEmpty else { return waiting }
        if waiting == nil, !store.keep(vals) { return nil }
        try? await settings.setSettings(dirty.map { ($0, nil) }, by: .user)
        return waiting ?? vals
    }

    /// Writes `snapshot` back; the kept copy goes only once that landed (else the next launch retries).
    func restoreDemoSettings(_ snapshot: SettingsFileValues, store: ImmersiveTourSettingsStore) async {
        guard let settings else { return }
        do {
            try await settings.restore(snapshot)
            store.clear()
        } catch {}
    }

    func closeWorkspaces(_ ids: [String]) async {
        guard daemon.connection != nil else { return }
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return }
        let work = WorkspaceLanes.shared.run(in: onboardingWindowID) {
            guard let conn = self.daemon.connection else { return nil }
            let targets: [(id: String, key: WorkspaceKey)] = unique.compactMap { id in
                if let key = self.daemon.store.workspace(id: id)?.key {
                    return (id, key)
                }
                if !id.hasPrefix("handle:"), UUID(uuidString: id) != nil {
                    return (id, WorkspaceKey(rawValue: id))
                }
                return nil
            }
            guard !targets.isEmpty else { return nil }
            self.beginInstantCloseWorkspaces(targets.map(\.id))
            await withTaskGroup(of: Void.self) { group in
                for target in targets {
                    group.addTask { _ = try? await conn.closeWorkspace(target.key, endTerminals: true) }
                }
            }
            for _ in 0..<25 {
                if targets.allSatisfy({ !self.workspaceExists($0.id) }) { break }
                await OnboardingClock.pause(milliseconds: 20, reason: "wait-close-ws")
            }
            self.reconcileWindowMembership()
            return nil
        }
        _ = await work.value
    }

    func bottomRightTerminalTargetPaneID(inWorkspace workspaceID: String) -> String? {
        guard let ws = daemon.store.workspaces.first(where: { $0.id == workspaceID }) else { return nil }
        let mounted = Set(mountedPaneIDs())
        return ws.screens.flatMap(\.panes)
            .last { pane in !pane.tabs.contains { $0.kind == .browser || hasAgentChatView(forTabID: $0.id) } }
            .flatMap { mounted.contains($0.id) ? $0.id : nil }
    }

    func collapseExtraPanes(keepingPaneID: String) {
        for paneID in mountedPaneIDs() where paneID != keepingPaneID {
            let info = paneTabInfos(inPaneID: paneID)
            let ids = info.tabs.map(\.id) + info.pageTabIDs.map(\.id)
            if !ids.isEmpty { closeTabs(ids, inPaneID: paneID) }
        }
    }

    func prewarmChatView(forWorkspaceID workspaceID: String) {
        guard let tab = daemon.store.workspaces.first(where: { $0.id == workspaceID })?
            .screens.flatMap(\.panes).flatMap(\.tabs)
            .first(where: { $0.kind != .pty }),
              !hasAgentChatView(forTabID: tab.id) else {
            return
        }
        ensureAgentChatView(forTabID: tab.id)
    }

    func openAgentChatReplacingBlankNewTab(inPaneID paneID: String) {
        let info = paneTabInfos(inPaneID: paneID)
        let blanks = info.tabs.filter(\.isNewTab).map(\.id)
        openAgentTab(inPaneID: paneID)
        guard !blanks.isEmpty else { return }
        Task { [weak self] in
            await OnboardingClock.pause(milliseconds: 120, reason: "close-blank-tab")
            guard let self else { return }
            let now = self.paneTabInfos(inPaneID: paneID)
            guard now.tabs.count + now.pageTabIDs.count > blanks.count else { return }
            self.closeTabs(blanks, inPaneID: paneID)
        }
    }

    func ensureCleanNewTabComposer(inPaneID paneID: String) {
        let info = paneTabInfos(inPaneID: paneID)
        let others = info.tabs.filter { !$0.isNewTab }.map(\.id)
        openNewTabPage(inPaneID: paneID, reusingShown: others.isEmpty)
        guard !others.isEmpty else { return }
        Task { [weak self] in
            await OnboardingClock.pause(milliseconds: 90, reason: "close-other-tabs")
            guard let self else { return }
            let now = self.paneTabInfos(inPaneID: paneID)
            guard now.tabs.count + now.pageTabIDs.count > others.count else { return }
            self.closeTabs(others, inPaneID: paneID)
        }
    }

    func tidyOnboardingTabs() {
        let info = paneTabInfos(inPaneID: nil)
        var toClose = info.pageTabIDs.filter(\.isSettings).map(\.id)
        var keptBlank = false
        for tab in info.tabs {
            if tab.isSettings {
                toClose.append(tab.id)
            } else if tab.isNewTab {
                if keptBlank { toClose.append(tab.id) } else { keptBlank = true }
            }
        }
        guard !toClose.isEmpty else { return }
        if toClose.count >= info.tabs.count + info.pageTabIDs.count {
            openNewTabPage(inPaneID: nil, reusingShown: false)
            Task { [weak self] in
                await OnboardingClock.pause(milliseconds: 90, reason: "tidy-tabs")
                self?.closeTabs(toClose, inPaneID: nil)
            }
        } else {
            closeTabs(toClose, inPaneID: nil)
        }
    }
}
