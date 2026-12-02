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
    /// Creates the browser and agent page hibernation, follows `browser.hibernation`, and starts the
    /// memory pressure source that also sizes the terminal warm set (the one budget of hidden GPU surfaces).
    /// It subscribes to the app's one ``MemoryPressureEvents`` (`memoryPressure`), which the new tab
    /// and page host spare pools share.
    func startHibernation(settings: SettingsController) {
        let hibernation = BrowserHibernation(cache: cache, memoryPressure: memoryPressure)
        cache.hibernation = hibernation
        hibernation.isPinned = { [weak self] key in self?.locateTabOnAnyMachine(key)?.0.pinned ?? false }
        hibernation.onPressureChange = { [weak self] level in self?.memoryPressureDidChange(level) }
        hibernation.isDownloading = { [weak self] key in self?.cache.pageRequests.downloads.isDownloading(tab: key) ?? false }
        hibernation.measureMemory = { [weak self] in
            guard let self else { return [:] }
            return await self.resources.sample(.everything).browserTabMemory()
        }
        hibernation.workspaceTabs = { [weak self] workspace, window in self?.windows.controller(for: window)?.shownTabsIfSelected(workspace) ?? [] }
        hibernation.agentPages = AgentPageHibernation(services: self)
        // On by default (#61534); CMUX_NEXT_CHAT_RENDERER_RECYCLE=0 turns it off so the bench can compare.
        if CEFChatRendererRecycle.isEnabledHere { hibernation.agentPages?.startRendererRecycle(services: self) }
        // The focused chat's own renderer only while a chat streams (memory-per-chat).
        cache.cef.followChatStreaming { AgentTurnStateStore.shared.hasWorkingSession }
        hibernation.follow(settings)
        hibernation.start()
    }

    func memoryPressureDidChange(_ level: MemoryPressureLevel) {
        let budget = WarmSetBudget.current(pressure: level)
        cache.setWarmBudget(budget)
        // Critical keeps only what shows, the parked workspaces too.
        if level == .critical { windows.controllers.forEach { $0.releaseParked() } }
        windows.controllers.forEach { $0.prewarm.pressureDidChange(level) } // a warning or worse: every warm-up ahead goes
        // The next Cmd-N's reservation goes (views, store, page); none is made again while `memoryPressure` does not allow
        // warming (the window's `reservedContent` asks it, reading the level again under pressure).
        windows.controllers.forEach { level == .normal ? $0.reservedContent.fill() : $0.reservedContent.drop() }
        if level != .normal { agentTabs.releaseReservedWorkspace(on: daemon.store, .pressure) }
        workspaceHibernation.pressureDidChange(level)
    }
}

// Workspace hibernation (plans/cmux-next/workspace-hibernation-DESIGN.md): what the Host forwards to.
extension AppServices {
    /// Whether tab `key` holds memory in this app: a terminal surface, a live page, a chat page.
    func holdsTabMemory(_ key: String) -> Bool { cache.holdsMemory(key) || madeAgentTabs?.existingView(key) != nil }

    /// A window opened or closed (`WindowManager.controllers`): none left means background mode (cx-ghagp), and a
    /// close can hide a space, so workspace hibernation re-plans (#30854).
    func windowsDidChange() {
        background.windowsDidChange(); workspaceHibernation.windowsDidChange()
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
