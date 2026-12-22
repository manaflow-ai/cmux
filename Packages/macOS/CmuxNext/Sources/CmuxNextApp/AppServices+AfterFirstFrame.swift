import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextCloudUI
import CmuxNextControl
import CmuxNextCrashReporting
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextUpdater
import CmuxNextWakeups

// Launch work no first frame needs: AppDelegate starts it once the first window's
// frame is committed (FirstFrameGate), so it never delays that frame (perf-launch-memory).
extension AppServices {
    /// Starts acpmux-backed feeds after the restored window's first frame. These observers do not
    /// affect the initial layout, but constructing and priming them opens sockets and reads the
    /// chat index on the launch path.
    func startPostFrameFeeds() {
        guard let settings else { return }
        // An attached daemon (`CMUX_NEXT_ACPMUX_ATTACH`) keeps its owner's chat settings.
        let acpmux = QuitAgents.environment(self)
        ChatSettingsPush.start(settings: settings, socketPath: acpmux?.isAttached == true ? nil : acpmux?.socketPath)
        chatsFeed?.keepCurrent()
        if let feed = chatsFeed { AgentPageChats.wire(agentTabs, to: feed, opener: chatsOpener) }
        NewTabPlacesFeed.wire(agentTabs, services: self)
        // The GitHub connection is deliberately off by default. Changes in
        // Settings apply to the one feed owner and never create a second
        // inbox store.
        Task { [weak self, weak settings] in
            guard let settings else { return }
            await settings.waitForLoad(atLeast: 1)
            for await github in ObservationStream({ settings.snapshot.feedGitHub }) {
                self?.feed.configureGitHub(enabled: github.enabled, pollIntervalSeconds: github.pollIntervalSeconds)
            }
        }
        dockMenu.start()
        DebugTimings.markLaunch("launch.post_frame_feeds")
    }

    /// SSH, server reach, the updater (Sparkle), the marked-tab watch and the link places.
    func startNonPaintServices() {
        LastAppCLIPointer.publishAtLaunch()
        // A design card made since this process started may still be entering the composer.
        work.post(.bestEffort, mayBlock: .files) {
            BrowserDesignModeController.tempFiles.removeLeftovers(before: LaunchTimesRecorder.processStart)
        }
        DaemonClosedHistory.emptyAgentHomeTrash()
        autoArchive.start()
        workspaceHibernation.start()
        ssh.start()
        if StudioDevice.isEnabledBuild, workspaceDeviceEnabled, machines.workspaceDevice == nil {
            let owner = DaemonService(machineID: "fexe-thin", mainWork: mainWork)
            let device = StudioDevice(host: self, machineID: owner.machineID, store: owner.store)
            machines.workspaceDevice = (device, owner)
            device.start()
        }
        serverReach.start()
        updater.start()
        let memoryReporter = MemoryPressureReporter(reporter: crashReporting.reporter)
        memoryPressureReporter = memoryReporter
        // Each level once: a reading that repeats it starts no sample and sends no event (MemoryPressureEvents).
        memoryPressureReportingObservation = memoryReporter.follow(memoryPressure)
        memoryPressure.refresh() // the level the app runs under now (the kernel sends no event for it)
        if crashRecovery.recovery.likelyOOM, let previous = crashRecovery.recovery.previous {
            Task.detached(priority: .utility) {
                let current = MemoryPressureSnapshot.current()
                let priorFootprint = previous.context?.footprintMegabytes ?? current.footprintMegabytes
                memoryReporter.notePreviousOOM(MemoryPressureSnapshot(
                    footprintMegabytes: priorFootprint, topOwners: current.topOwners, uptimeNanos: current.uptimeNanos))
            }
        }
        // The run's crash breadcrumbs: counts and kinds only, never a title, URL, path or terminal text. The
        // run marker reads the footprint when it writes them (AppRunMarker.encoding).
        crashRecovery.recordContext(on: actionBudget.samples(everyRun: true)) { [weak self] in
            guard let self else { return CrashContext(updated: Date(), windows: 0, workspaces: 0, tabKinds: [], focusedPane: nil, browserEngine: nil, browserFailures: 0, footprintMegabytes: 0, actions: []) }
            let workspaces = daemon.store.workspaces
            let runs = actionBudget.recent(CrashContext.actionLimit).map { (id: $0.id.rawValue, entrypoint: $0.entrypoint.rawValue, startUptimeNanos: $0.startUptimeNanos) }
            return CrashContext(updated: Date(), windows: windows.controllers.count, workspaces: workspaces.count,
                                tabKinds: workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).map(\.kind.rawValue),
                                focusedPane: windows.active?.focusedPane?.selectedTab?.kind.rawValue, browserEngine: cache.cef.startReport.state,
                                browserFailures: cache.cef.crashLog.total, footprintMegabytes: 0,
                                actions: CrashContext.actions(runs, now: Date(), nowUptimeNanos: ActionBudgetMonitor.now()))
        }
        // Needs you's marked tabs (tab-attention-v1) for every agent page and the palette.
        attentionTabsWatch = AttentionTabsWatch(tabs: attentionTabs, machines: { [weak self] in
            self?.machines.daemons.filter { $0.supports(DaemonCapability.tabAttentionRequestID.rawValue) }.map { (machine: $0.machineID, store: $0.store) }
        }, onChange: { [weak self] items, eligibleRequests in
            self?.notifications.attention.marksChanged(items, eligibleRequests: eligibleRequests)
        })
        attentionTabs.places.follow({ [weak self] in self?.linkPlaceWorkspaces() }, titles: .init(workspace: { [weak self] in self?.shownWorkspaceName($0) ?? $0.displayName }, tabs: { [weak self] in self.map(SidebarBridge.tabTitle) ?? { $1.displayTitle } }))
        DebugTimings.markLaunch("launch.non_paint_services")
    }

    /// Warm-ups for later tabs (WebKit for agent pages, Chromium)
    /// and the agent tab import. Each reads current state when it starts, so nothing the window build did is missed.
    func startLaterTabWarmups() {
        AgentPaneView.startWarmup()
        DebugTimings.markLaunch("launch.agent_page_warmup")
        if !crashRecovery.recovery.isSafeRestart { startChromiumWarmup() }
        AgentTabImport.start(self)
        DebugTimings.markLaunch("launch.post_window_warmups")
    }

    /// The New Tab spare page and the page host pool's spare: pages nobody sees, once the open workspace is live (CMUX-629).
    func startHiddenPageSpares() {
        newTabSpares.prewarm(); newTabSpares.start()
        pageHostPool.start(isMainWindow: { [weak self] window in self?.windows.controllers.contains { $0.window === window } == true },
                           fallback: { [weak self] window in self?.windows.controllers.compactMap(\.window).first { $0 !== window && $0.isVisible } })
        pageHostPool.onSpareReady = { [weak self] _ in self?.settingsWindow.kept.spareReady() } // Settings, made ahead of its key once opened
        newTabSpares.onPaneLayoutChange = { [weak self] in if self?.pageHostPool.isLikely == true { self?.settingsWindow.kept.warm() } }
    }
}
