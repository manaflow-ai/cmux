public import CmuxNextWakeups
public import CmuxNextHibernation
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextResources
import CmuxNextSettings

// Browser hibernation and the memory-budgeted warm sets
// (plans/cmux-next/tab-lifecycle.md).
extension AppServices {
    /// Creates the browser and agent page hibernation and follows `browser.hibernation` (its levels also size the warm sets).
    func startHibernation(settings: SettingsController) {
        let hibernation = makeBrowserHibernation()
        hibernation.isPinned = { [weak self] key in self?.locateTabOnAnyMachine(key)?.0.pinned ?? false }
        hibernation.isDownloading = { [weak self] key in self?.cache.pageRequests.downloads.isDownloading(tab: key) ?? false }
        hibernation.measureMemory = { [weak self] in await self?.resources.sample(self?.hibernationMemoryTarget ?? .pages([])).browserTabMemory() ?? [:] }
        hibernation.workspaceTabs = { [weak self] workspace, window in self?.windows.controller(for: window)?.shownTabsIfSelected(workspace) ?? [] }; hibernation.screenTabs = { [weak self] screen, window in self?.windows.controller(for: window)?.shownTabsIfScreenSelected(screen) ?? [] }
        hibernation.agentPages = AgentPageHibernation(services: self)
        hibernation.internalPages = InternalPageHibernation(services: self)
        // Sweep unowned hidden agent pages before GC/recycle checks; recycle on unless CMUX_NEXT_CHAT_RENDERER_RECYCLE=0 (#61534).
        cache.cef.beforePageRendererChecks { [weak self] in self?.madeAgentTabs?.sweepOrphans() }
        if CEFChatRendererRecycle.isEnabledHere { hibernation.agentPages?.startRendererRecycle(services: self) }
        cache.cef.followChatStreaming { AgentTurnStateStore.shared.hasWorkingSession } // own renderer only while streaming (memory-per-chat)
        hibernation.follow(settings); hibernation.start()
    }

    /// What memory-pressure hibernation measures: the browser pages it may discard (`BrowserHibernation.candidate`).
    var hibernationMemoryTarget: ResourceTarget { .pages(Array(cache.browsers.keys)) }

    /// The browser hibernation, on the cache; started, it hands each level `memoryPressure` gives it to ``memoryPressureDidChange(_:)``.
    func makeBrowserHibernation() -> BrowserHibernation {
        let hibernation = BrowserHibernation(cache: cache, memoryPressure: memoryPressure); cache.hibernation = hibernation
        hibernation.onPressureChange = { [weak self] level in self?.memoryPressureDidChange(level) }
        return hibernation
    }

    func memoryPressureDidChange(_ level: MemoryPressureLevel) {
        let budget = WarmSetBudget.current(pressure: level)
        cache.setWarmBudget(budget)
        // Critical keeps only what shows, the parked workspaces too.
        if level == .critical { windows.controllers.forEach { $0.releaseParked() } }
        windows.controllers.forEach { $0.prewarm.pressureDidChange(level) } // a warning or worse: every warm-up ahead goes
        windows.controllers.forEach { level == .normal ? $0.reservedContent.fill() : $0.reservedContent.drop() } // the next Cmd-N's (views, store, page); its refill asks `memoryPressure`
        windows.controllers.forEach { $0.topPages.pressureDidChange(level) }
        if level != .normal {
            (pages.provider(.settings) as? SettingsWindowService)?.kept.dropKept()
            agentTabs.releaseReservedWorkspace(on: daemon.store, .pressure)
            madeAgentTabs?.scheduleOrphanSweep()
        }
        workspaceHibernation.pressureDidChange(level)
    }
}

// Workspace hibernation (plans/cmux-next/workspace-hibernation-DESIGN.md): what the Host forwards to.
extension AppServices {
    /// Whether tab `key` holds memory in this app: a terminal surface, a live page, a chat page, or an internal page.
    func holdsTabMemory(_ key: String) -> Bool { cache.holdsMemory(key) || madeAgentTabs?.existingView(key) != nil || pages.existingView(key) != nil }

    /// A window opened or closed (`WindowManager.controllers`): none left means background mode (cx-ghagp), and a
    /// close can hide a space, so workspace hibernation re-plans (#30854).
    func windowsDidChange() {
        background.windowsDidChange(); workspaceHibernation.windowsDidChange(); madeAgentTabs?.scheduleOrphanSweep()
        chiefSidePanel.windowsDidChange(dockFrames) // a new window gets Chief in Side Panel
    }

    /// Unmounts workspace `id` in every window, then frees its tabs' surfaces and pages.
    func hibernateWorkspace(_ id: String, byPerson: Bool = false) {
        windows.releaseParked(id)
        cache.hibernateTabs(machines.workspace(id: id)?.0.screens.flatMap(\.panes).flatMap(\.tabs).map(\.id) ?? [], byPerson: byPerson)
    }
}

// The app's one-shot timer is workspace hibernation's deadline (plans/cmux-next/workspace-hibernation-DESIGN.md).
extension DemandTimer: WorkspaceHibernationDeadline {}
