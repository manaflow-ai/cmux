import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextSidebarRowKeys
import CmuxNextWorkspaceNaming

/// The wiring of the app's sidebar row changes (`rowChanges`): its resolvers over this app's stores, and the list
/// of the values every row reads (`SidebarSharedRowInputs`: one observation a source, a change maps all rows once).
extension AppServices {
    /// Hands `rowChanges` to the stores made before the app, installs the resolvers and checks every sink; once,
    /// where `init` ends.
    func wireRowKeys() {
        // The app-wide instances a row reads: each takes the root's sink here, and is listed in `rowSinks`.
        // EXTEND with each one that gains `rows` (`AgentLaneStore.shared` and `.chief`, `AgentPriorityMarks.shared`,
        // `SubagentTabTitles.shared`, `IconAssetImages.shared`): one line here, one in `rowSinks`.
        AgentTurnStateStore.shared.rows = rowChanges
        ProgramStatusSeenStore.shared.rows = rowChanges
        StatusMapping.shared.rows = rowChanges
        IconAssetImages.shared.rows = rowChanges
        var resolvers = SidebarRowResolvers(stores: { [weak self] in self?.machines.daemons.map(\.store) ?? [] })
        resolvers.renamedTab = { [weak self] id in self?.madeAgentTabs?.resolve(id) } // never makes the tab store
        // A Cloud chat a Mac tab shows in place: the Mac tab's workspace reads the Cloud tab and its workspace.
        resolvers.macTabsShowing = { [weak self] id in (self?.madeAgentTabs?.frontedChats.mac(showingTab: id)).map { [$0.key] } ?? [] }
        resolvers.macTabShowingWorkspace = { [weak self] id in self?.madeAgentTabs?.frontedChats.mac(showingWorkspace: id)?.key }
        resolvers.install(in: rowChanges)
        // A store on another sink writes what no row feed hears: its rows go stale with no error, so no launch passes it.
        let detached = detachedRowSinks
        precondition(detached.isEmpty, "sidebar row changes: not reporting to AppServices.rowChanges: \(detached.joined(separator: ", "))")
    }

    /// `debug.sidebar_perf`: the sidebar's work counters with the row changes' (`row_keys_*`: reports published,
    /// workspaces named, each all-rows cause, audit misses), and per window feed the rows mapped by a name
    /// (`row_maps_named`) and by an observation only (`row_maps_heard`, audited feeds). `audit`: turns every window's
    /// audit of the keyed sources on or off first (a Release build runs without it), so a bench run can assert zero
    /// misses; `row_keys_audited` says how many windows audit now.
    func sidebarPerf(reset: Bool, audit: Bool?) -> [String: Int] {
        let feeds = windows.controllers.map(\.sidebar.rowFeed)
        if let audit { for feed in feeds { feed.audit(audit) } }
        var report = SidebarView.perfCounters(reset: reset, rows: rowChanges)
        report["row_keys_audited"] = feeds.count(where: \.audits)
        report["row_keys_missed_rows"] = feeds.reduce(0) { $0 + $1.keyMisses.count }
        return report
    }

    /// Every store a sidebar row reads that exists now, by name, with the sink it reports to. Each store the app
    /// makes took `rowChanges` in its `init`; the app-wide instances took it in ``wireRowKeys()``.
    var rowSinks: [(store: String, sink: WorkspaceRowChanges)] {
        var sinks: [(store: String, sink: WorkspaceRowChanges)] = [
            ("AgentTurnStateStore.shared", AgentTurnStateStore.shared.rows),
            ("ProgramStatusSeenStore.shared", ProgramStatusSeenStore.shared.rows),
            ("StatusMapping.shared (SidebarStatusSeenStore)", StatusMapping.shared.rows),
            ("IconAssetImages.shared", IconAssetImages.shared.rows),
            // EXTEND: the app-wide instances `wireRowKeys()` lists.
            ("AgentCloudStartTitles", cloudStartTitles.rows),
            ("WindowRegistryStore", windows.registry.rows),
        ]
        sinks += machines.daemons.map { ("DaemonStore(\($0.machineID))", $0.store.rows) }
        sinks += windows.states.values.map { ("TabSelectionMemory(window \($0.id))", $0.selection.rows) }
        if let tabs = madeAgentTabs { sinks.append(("NewTabPageIDs", tabs.pageTabs.rows)) } // never makes the tab store
        return sinks
    }

    /// The names of the stores in ``rowSinks`` that do not report to the root's `rowChanges` (none, in a wired app).
    var detachedRowSinks: [String] {
        (rowChanges.isRoot ? [] : ["AppServices.rowChanges (not the root instance)"]) + rowSinks.filter { $0.sink !== rowChanges }.map(\.store).sorted()
    }

    /// Starts the one observer of the values every row reads: called by each window's sidebar before its first pass
    /// (it reads `HomeService`, which launch makes late), started once.
    func observeSharedRowInputs() {
        guard !sharedRowInputs.isStarted else { return }
        let machines = machines
        sharedRowInputs.follow([
            .init("CloudFrontedChats") { [weak self] in _ = self?.agentTabs.frontedChats.workspaceIDs },
            .init("DesignSettings") { _ = (DesignSettings.shared.statusBehavior, DesignSettings.shared.statusIndicator.honoredStyleSources, DesignSettings.shared.sidebarSections) },
            .init("SidebarTunables") {
                _ = (SidebarTunables.laneStatus.value, SidebarTunables.rowStatus.value, SidebarTunables.nowLine.value)
                _ = (SidebarTunables.laneFixture.value, SidebarTunables.subagentFixture.value, SidebarTunables.presenceDots.value, WorkspaceAutoNameTunables.variant.value)
            },
            .init("HarnessIconBook.icons") { [weak self] in _ = self?.harnessIcons.icons },
            .init("TabFaviconStore") { [weak self] in _ = (self?.favicons.revision, self?.favicons.kept.revision) },
            .init("BrowserProfileService.book") { [weak self] in _ = self?.browserProfiles.book },
            .init("MachineRegistry") { [weak machines] in
                guard let machines else { return }
                _ = (machines.cloud, machines.ssh, machines.servers)
                for daemon in machines.daemons { _ = daemon.store.identity }
            },
            .init("HomeService") { [weak self] in
                guard let home = self?.home else { return }
                _ = (home.conversations, home.chiefNames, home.cloudChiefs, home.chiefFaces)
            },
            settingsRowInput,
        ])
    }

    /// `settings` is a plain property set after launch: every row reads the new controller's snapshot.
    var settingsRowInput: SidebarSharedRowInputs.Source { .init("SettingsController.snapshot") { [weak self] in _ = self?.settings?.snapshot } }
}
