import AppKit
import CmuxNextBrowser
import CmuxNextDaemon
@testable import CmuxNextOnboarding
import CmuxNextSettings
import Foundation

@MainActor
final class FakeImmersiveAdapter: ImmersiveOnboardingAppAdapter {
    let daemonStore = DaemonStore()
    var daemonConnection: DaemonConnection? { nil }
    func sendDaemonNotification(_ label: String, _ work: @escaping @Sendable (isolated DaemonConnection) async throws -> Void) {}
    func runOnOnboardingWorkspaceLane(_ work: @escaping @MainActor () async -> Void) async { await work() }
    var settings: SettingsController? { nil }
    var workspaces: [ImmersiveWorkspaceSummary] = []
    var currentWorkspaceID: String?
    var closedWorkspaceIDs: [String] = []
    var ready = true
    var classicAvailability: ImmersiveClassicImportAvailability = .unavailable
    var classicResult: ImmersiveClassicImportResult = .nothingSaved
    var classicProgressSteps: [Double] = []
    var window: NSWindow?
    var recoveredWindow: NSWindow?
    var ensureWindowCalls = 0
    var mountedPanes: [String] = []
    var chatPane: String?
    var focusedPaneIDs: [String] = []
    var performedActions: [(id: String, paneID: String?)] = []

    func isAppAndDaemonReady() -> Bool { ready }
    func allWorkspaceSummaries() -> [ImmersiveWorkspaceSummary] { workspaces }
    func workspaceExists(_ id: String) -> Bool { workspaces.contains { $0.id == id } }
    func activeWorkspaceID() -> String? { currentWorkspaceID }
    func closeWorkspaces(_ ids: [String]) async {
        closedWorkspaceIDs.append(contentsOf: ids)
        let set = Set(ids)
        workspaces.removeAll { set.contains($0.id) }
    }
    func probeClassicImport() async -> ImmersiveClassicImportAvailability { classicAvailability }
    func runClassicImport(progress: @escaping @MainActor (Double) -> Void) async -> ImmersiveClassicImportResult {
        for step in classicProgressSteps { progress(step) }
        return classicResult
    }

    func existingBrowserTab(_ tabID: String) -> (any BrowserTab)? { nil }
    func localBrowserTabIDs() -> [String] { [] }
    func browserTabCurrentURL(_ tab: TabModel) -> String { "" }
    func isStandInPane(_ paneID: PaneID) -> Bool { false }
    func paneHandle(id: String) -> PaneID? { nil }
    func hasAgentChatView(forTabID tabID: String) -> Bool { false }
    func ensureAgentChatView(forTabID tabID: String) {}
    func mountedPaneIDs() -> [String] { mountedPanes }
    func beginInstantCloseWorkspaces(_ ids: [String]) {}
    func reconcileWindowMembership() {}
    func realAppWindow() -> NSWindow? { window }
    func ensureOnboardingWindow() async -> NSWindow? {
        ensureWindowCalls += 1
        if window == nil { window = recoveredWindow }
        return window
    }
    func focusRealWindow() {}
    func sidebarWidth() -> CGFloat { 220 }
    func isSidebarHidden() -> Bool { false }
    func setSidebarVisible(_ visible: Bool, animated: Bool) {}
    func beat4TargetRowRectInWindow(workspaceID: String) -> NSRect? { nil }
    func setSidebarVisibleWorkspaceIDs(_ ids: Set<String>?, first: String?) {}
    func setNewTabPrewarm(count: Int?) {}
    func makeOnboardingModel() -> OnboardingModel { OnboardingModel(services: MockOnboardingServices(), step: .importData) }
    func agentIcon(_ agent: OnboardingAgent, side: CGFloat) -> NSImage? { nil }
    func setActionLock(active: Bool, allowedActionIDs: Set<String>, isInternalAllowed: @escaping @MainActor () -> Bool, onBlocked: (@MainActor () -> Void)?) {}
    func performAppAction(_ id: String, paneTargetID: String?, opensTerminal: Bool, urlArgument: String?) -> Bool {
        performedActions.append((id: id, paneID: paneTargetID))
        return true
    }
    func notifyOnboardingFinished(completed: Bool) {}
    func isShowingTopPage() -> Bool { false }
    func createDemoWorkspace(name: String, withAgentChat: Bool, opensNewTabPage: Bool, command: String?) async -> String? { nil }
    func startQuietOptimisticWorkspace(name: String, withAgentChat: Bool, opensNewTabPage: Bool, belowWorkspaceID: String?, hidePendingRow: Bool) -> (id: String, confirm: @MainActor () async -> String?) { ("demo", { nil }) }
    func selectWorkspace(_ id: String) {}
    func mountedWorkspaceID() -> String? { nil }
    func focusedOrFirstPaneID() -> String? { nil }
    func agentChatPaneID() -> String? { chatPane }
    func focusPane(_ paneID: String, refreshAttention: Bool) { focusedPaneIDs.append(paneID) }
    func promoteCurrentNewTabToChat() {}
    func paneTabInfos(inPaneID paneID: String?) -> (tabs: [(id: String, isPTY: Bool, isNewTab: Bool, isSettings: Bool)], pageTabIDs: [(id: String, isSettings: Bool)], selectedID: String?) { ([], [], nil) }
    func selectTab(_ id: String, inPaneID paneID: String?) {}
    func closeTabs(_ ids: [String], inPaneID paneID: String?) {}
    func openNewTabPage(inPaneID paneID: String?, reusingShown: Bool) {}
    func allAgentPaneViews() -> [NSView] { [] }
    func openAgentTab(inPaneID paneID: String) {}
    func openTerminalTab(inPaneID paneID: String, typing command: String?) {}
    func isCurrentTabNewTabPage(inPaneID paneID: String) -> Bool { false }
    func hasActiveAgentChatView() -> Bool { false }
    func callAgentChatScript(_ script: String, arguments: [String: Any], inPaneID paneID: String?, timeoutMs: Int) async -> Any? { nil }
    func openBrowserTab(inPaneID paneID: String, url: URL, splitRight: Bool, useWebKit: Bool, onSurface: @escaping @MainActor (String) -> Void) {}
    func sendCursorStep(action: String, session: String, target: String, x: Double?, y: Double?) {}
    func markCursorCompletedAndFadeOut(session: String) {}
}
