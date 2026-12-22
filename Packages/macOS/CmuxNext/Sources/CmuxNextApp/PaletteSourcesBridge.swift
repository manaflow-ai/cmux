import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextAgentLanes
import CmuxNextBridge
import CmuxNextCloudUI
import CmuxNextDaemonService
import CmuxNextDaemon
import CmuxNextPalette
import CmuxNextServer
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextSidebarActions

/// Feeds the palette's workspace and tab pages from the daemon store.
enum PaletteSourcesBridge {
    static func make(services: AppServices) -> PaletteSources {
        var sources = makeBase(services: services)
        // Search (Cmd-Shift-A and the sidebar's Search button, plans/cmux-next/sidebar-search.md): history by
        // kind and the agent chats join the palette's own sources. Cmd-P lists only the open items. Agent chats
        // and agent sessions also make up the Chats & agents scope.
        sources.searchContributions = HistoryPalettePages.searchContributions(services) + [
            PaletteSearchContribution(id: "agentChats", title: AgentChatsPalettePage.title, order: 30, searchesChats: true) { [weak services] in
                services.map { AgentChatsPalettePage(services: $0).page() }
            },
        ]
        // A typed path or web address: Open it, or Ask Agent about it (Cmd-P, Cmd-Shift-P and Search).
        sources.goTo = AppPaletteGoToSource(services: services)
        // A browser profile argument typed with a name no profile has: Create Browser Profile “name”,
        // then the action runs on it (New Tab with Browser Profile…).
        sources.targetCreators[.browserProfile] = BrowserProfileTargetSource.creator(services: services)
        // cmux.json `palette.scopes.<id>.prefix`, read on every open.
        sources.scopePrefixes = { [weak services] in
            let assigned = services?.settings?.snapshot.paletteScopePrefixes.assigned ?? [:]
            return Dictionary(uniqueKeysWithValues: assigned.map { (PaletteScopeID($0.key), $0.value) })
        }
        // cmux.json `palette.aliases`, `palette.pins` and the palette's `experiments.*`, read on every open.
        sources.rankSettings = { [weak services] in
            guard let services else { return PaletteRankSettings() }
            let setting = PaletteRankingSetting(services.settings?.fileRoot ?? .object([:]))
            // A renamed action's former id still names it.
            let canonical = { (id: String) in services.registry.canonicalID(for: ActionID(rawValue: id)).rawValue }
            var aliases: [String: [String]] = [:]
            for (id, words) in setting.aliases { aliases[canonical(id), default: []] += words }
            var seen = Set<String>()
            return PaletteRankSettings(aliases: aliases, pins: setting.pins.map(canonical).filter { seen.insert($0).inserted },
                                       remembersSearches: setting.remembersSearches, experiments: PaletteExperiments(look: PaletteV2Look(setting: setting.paletteV2), preview: setting.palettePreview))
        }
        // Theme rows draw the theme's swatch strip (R98), from the catalog's
        // cache (read off the main thread at launch).
        sources.argumentSwatches = { [weak services] source, value in
            guard source == ActionSuggestions.ghosttyThemes else { return [] }
            return services?.themes.catalog.swatches(for: value) ?? []
        }
        return sources
    }

    private static func makeBase(services: AppServices) -> PaletteSources {
        PaletteSources(workspaces: WorkspaceSource(services: services), tabs: TabSource(services: services),
                       navigation: AppPaletteNavigationSource(services: services),
                       openIn: EditorOpenInSource(catalog: services.editorCatalog, focus: { [weak services] in services?.windows.active?.focusedPane.map { pane in EditorOpenInSource.Focus(folder: pane.daemon.isLocal ? NewTerminalStart.folder(of: pane.selectedTab, services: pane.services) : nil, chat: pane.currentTabKey.flatMap { pane.services.agentTabs.existingView($0) } != nil) } }, perform: { [weak services] id, arguments in _ = services?.registry.perform(id, invocation: ActionInvocation(arguments: arguments, origin: .user)) }),
                       targets: targetSource(services),
                       context: { [weak services] in services.map(capturedTargets) ?? [] },
                       // Theme pickers preview the highlighted theme live.
                       argumentPreview: { [weak services] action, _, value, target in
                           services?.themes.pickerPreview(action, value: value, target: target)
                       })
    }

    /// Target lists for the palette's argument pages, each kind from its
    /// owner; rename prompts also start from the titles listed here. Tab
    /// groups come first: their source narrows the list for the saved-group
    /// actions (`targets(of:for:)`). `chats` lists the Priority view's
    /// chats; a test passes its own.
    static func targetSource(_ services: AppServices, chats: AgentPriorityChats = .app) -> any PaletteTargetSource {
        let windows = WindowTargetSource(services: services)
        let profiles = BrowserProfileTargetSource(services: services, next: windows)
        let screens = ScreenTargetSource(services: services, next: profiles)
        let spaces = SpaceAndPaneTargetSource(services: services, next: screens)
        let sections = SidebarSectionTargetSource(document: { [weak services] in services?.sidebarLayout.document ?? SidebarLayoutDocument(sections: []) },
            workspacesTitle: SidebarSectionStrings.workspacesSection, untitledTitle: SidebarSectionStrings.untitledSection, next: spaces)
        let groups = TabAndGroupTargetSource(services: services, next: PriorityChatTargetSource(chats: chats, next: sections))
        let sidebarApps = RefreshingPaletteTargetSource(kind: .sidebarItem,
            actions: Set(services.registry.descriptors.filter { $0.paletteTargetSource == "sidebarApps" }.map(\.id)),
            next: groups, read: { sections.appTargets() })
        var bookmarkTargets: any PaletteTargetSource = sidebarApps
        let bookmarkSources: [String?] = [nil, "bookmarks", "bookmarkFolders"]
        for source in bookmarkSources {
            let actions = Set(services.registry.descriptors.filter { $0.paletteTarget == .bookmark && $0.paletteTargetSource == source }.map(\.id))
            bookmarkTargets = RefreshingPaletteTargetSource(kind: .bookmark, actions: actions, next: bookmarkTargets,
                                                            read: { profiles.bookmarks(source: source) })
        }
        let descriptors = services.registry.descriptors.filter { $0.paletteTarget == .machine }
        let all = RefreshingPaletteTargetSource(kind: .machine, actions: Set(descriptors.filter { $0.paletteTargetSource == nil }.map(\.id)),
                                                next: bookmarkTargets, read: { windows.machines(includeDisconnected: true) })
        let remote = RefreshingPaletteTargetSource(kind: .machine, actions: Set(descriptors.filter { $0.paletteTargetSource == "remote" }.map(\.id)),
                                                   next: all, read: { windows.machines(includeDisconnected: true).filter { $0.id != MachineRegistry.localID } })
        let remoteGroups = RefreshingPaletteTargetSource(kind: .machine, actions: ["remote.removeGroup"], next: remote) { [weak services] in
            guard let services, let store = services.sidebarDoc.activeStore else { return [] }
            return windows.machines(includeDisconnected: true).filter {
                guard let session = services.machines.anyDaemon(machine: $0.id)?.store.registryID else { return false }
                return store.records.sections["sec_m_\(session)"]?.hostGroup == true
            }
        }
        let ssh = RefreshingPaletteTargetSource(kind: .machine, actions: Set(descriptors.filter { $0.paletteTargetSource == "ssh" }.map(\.id)), next: remoteGroups) { [weak services] in
            guard let services else { return [] }
            let rows = services.machines.ssh.map { PaletteTargetOption(id: $0.machineID, title: $0.host.label, symbol: "server.rack") }
            guard rows.isEmpty, let title = services.registry.title(for: "machine.add") else { return rows }
            return [PaletteTargetOption(id: "add-machine", title: title, symbol: "plus", recovery: PaletteTargetRecovery(action: "machine.add", title: title))]
        }
        return AgentChatDestinations(services: services).paletteTargets(next: services.joinedMachines.paletteTargets(descriptors, next: ssh))
    }

    /// The active window's focused objects when the palette opens: the
    /// selected tab of the focused pane, its group, the pane, the shown
    /// screen, workspace and window.
    static func capturedTargets(_ services: AppServices) -> [ActionTargetRef] {
        guard let window = services.windows.active else { return [] }
        var refs: [ActionTargetRef] = []
        refs.append(ActionTargetRef(kind: .machine, id: window.state.machineID))
        if let pane = window.focusedPane {
            if let selected = pane.stripModel.selectedID {
                if let group = pane.tab(selected)?.tabGroup { refs.append(ActionTargetRef(kind: .tabGroup, id: group.rawValue)) }
                refs.append(ActionTargetRef(kind: .tab, id: selected.rawValue))
            }
            refs.append(ActionTargetRef(kind: .pane, id: pane.paneKey))
        }
        if let content = window.content, let screen = content.layoutModel.activeScreenID {
            if let group = content.workspace.screens.first(where: { $0.id == screen.rawValue })?.group {
                refs.append(ActionTargetRef(kind: .screenGroup, id: group.rawValue))
            }
            refs.append(ActionTargetRef(kind: .screen, id: screen.rawValue))
        }
        if let workspace = window.state.workspaceID { refs.append(ActionTargetRef(kind: .workspace, id: workspace)) }
        refs.append(ActionTargetRef(kind: .window, id: window.state.id))
        return refs
    }

    final class WorkspaceSource: PaletteWorkspaceSource {
        private unowned let services: AppServices
        init(services: AppServices) { self.services = services }

        var workspaces: [PaletteWorkspace] {
            let shown = services.windows.active?.state.workspaceID
            var groupNames: [String: String] = [:]
            for group in AppPaletteNavigationSource.groups(services) {
                for id in group.workspaceIDs where groupNames[id] == nil { groupNames[id] = group.name }
            }
            let ranks = services.windows.active?.sidebar.model.workspaceRanks() ?? [:]
            let subagents = ChiefSubagentIDs.live
            let closing = TabSearchFactsBuilder.closing(services), resolver = TabTitleResolver(services: services)
            let lastActive = TabSearchFactsBuilder.lastActive(services)
            let windows = services.windows
            return services.machines.allWorkspaces.filter { !windows.isOfOtherInstance($0.0.id) }.map { workspace, daemon in // another machine's rows name it; a separate window's are its own
                let tabs = workspace.screens.flatMap(\.panes).flatMap(\.tabs)
                // A lone tab is its workspace (Go to Workspace lists no row of its own): its words find this row.
                let live = tabs.filter { !closing.contains($0.id) }, lone = live.count == 1 && !HomeRules.isHome(workspace) ? live.first : nil
                let title = services.shownWorkspaceName(workspace)
                // A tab that alone repeats the name is this row too (NavigationPaletteProvider.distinctTitles); an untitled chat reads as it.
                let repeating = lone == nil ? PaletteWorkspace.loneRepeat(live, of: title) { var named = resolver; named.workspaceName = title; return named.title($0) } : nil
                let cwd = tabs.first { $0.cwd != nil }?.cwd
                // A Chief subagent's workspace is found by the id the Chief gave it (`a612`).
                let agentID = subagents.id(name: workspace.displayName, chats: tabs.compactMap(\.agentSession))
                // Named as its sidebar row is: a default-named workspace reads as its front tab.
                return PaletteWorkspace(id: workspace.id, title: title, directory: cwd,
                                        isSelected: workspace.id == shown, unreadCount: workspace.unreadCount,
                                        groupName: groupNames[workspace.id], machineName: services.otherMachineName(daemon),
                                        agentID: agentID,
                                        keywords: (lone ?? repeating).map { PaletteWorkspace.loneTabWords(title: resolver.title($0), url: $0.url, session: $0.agentSession?.session) } ?? [],
                                        sidebarRank: ranks[workspace.id], lastUsed: tabs.compactMap { lastActive[$0.id] }.max(), tabCount: live.count) // latest tab focus
            }
        }

        func hasWorkspace(id: String) -> Bool { services.machines.workspace(id: id) != nil } // perf-hot: 0.01ms workspace-switch (O(1) per daemon, no row built)

        // An open Cmd-P lists a workspace that reaches the stores after its sidebar row showed (CmdPSwitchMovesSidebarSelectionTests).
        func followChanges(_ changed: @escaping @MainActor () -> Void) -> AnyObject? {
            PaletteSourceFollow(listing: { [weak services] in services.map { app in app.machines.allWorkspaces.map { "\($0.0.id)\u{1F}\(app.shownWorkspaceName($0.0))" } } ?? [] }, changed: changed)
        }
        func selectWorkspace(id: String) {
            // No active window (all closed, CLI run): show it in its own window, else a new one.
            guard let window = services.windows.active else { _ = services.windows.reveal(workspaceID: id); return }
            // Keep a workspace already listed in this window on the same selection path as a sidebar
            // click and the numbered navigation shortcuts, so its row highlight moves in the same turn.
            // A workspace owned by another window keeps the palette's global show behavior.
            if services.windows.registry.value.lists(id, in: window.state.id) {
                SidebarNavigation.activate(.workspace(WorkspaceID(id)), in: window, services)
            } else {
                services.windows.show(workspaceID: id, in: window.state)
            }
        }

        func renameWorkspace(id: String, to title: String) {
            guard let (workspace, daemon) = services.machines.workspace(id: id), let key = workspace.key else { return }
            daemon.send("rename-workspace") { connection in _ = try await connection.renameWorkspace(key, to: title) }
        }

        /// The row's "Close Workspace" is an entrypoint of `closeWorkspace`, as the sidebar row's close button
        /// (`SidebarBridge+Intents`): the row leaves and the selection moves in this turn (`WorkspaceCloseFlow`), a
        /// running program is asked about, and the action's own target reason refuses Home (`HomeRules`).
        func closeWorkspace(id: String) {
            services.registry.perform("closeWorkspace", invocation: ActionInvocation(closingRow: id))
        }
    }

    final class TabSource: PaletteTabSource {
        private unowned let services: AppServices
        init(services: AppServices) { self.services = services }

        var tabs: [PaletteTab] {
            let selected = services.windows.active?.focusedPane?.selectedTab?.id
            // The strip's title rule: an agent chat by its chat, never its record's `about:blank`.
            var titles = TabTitleResolver(services: services)
            let windows = services.windows
            return services.machines.allWorkspaces.map(\.0).filter { !windows.isOfOtherInstance($0.id) }.flatMap { workspace in // a separate window's are its own
                titles.workspaceName = AgentChatTabTitle.workspaceName(workspace)
                return workspace.screens.flatMap(\.panes).flatMap(\.tabs).map { tab in
                    PaletteTab(id: tab.id, title: titles.title(tab),
                               workspaceTitle: workspace.displayName, kind: tab.kind == .browser ? .browser : .terminal,
                               isSelected: tab.id == selected)
                }
            }
        }

        /// Switch to tab: `tab.focus`, the one reveal that shows the tab's workspace and screen,
        /// selects the tab and focuses its pane. Selecting through the pane alone missed a tab in
        /// another workspace: the window swaps that workspace's content in on a later turn, so
        /// its pane was not there yet and the jump landed on the workspace (Leo 2026-10-19).
        func selectTab(id: String) {
            _ = services.registry.perform("tab.focus", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: id), origin: .user))
        }

        func renameTab(id: String, to title: String) {
            guard let (tab, pane) = services.locateTabOnAnyMachine(id) else { return }
            let surface = tab.surface
            services.daemon(for: pane).send("rename-surface") { connection in try await connection.renameTab(surface, to: title) }
        }

        func closeTab(id: String) {
            guard let (_, pane) = services.locateTabOnAnyMachine(id), let controller = services.paneController(for: pane) else { return }
            controller.close([StripTabID(id)])
        }
    }
}

extension AgentChatDestinations {
    init(services: AppServices) {
        let (host, machines) = (services.agentTabs.host, services.agentTabs.cloudMachines)
        self.init(localTitle: WorkspaceVerbStrings.thisMac, peers: { try await host.chatPeers() }, cloud: {
            AgentPaneCloudEnvironmentsFlag.cloudReleased ? await machines.list?() ?? .init(signedIn: false, loaded: false, machines: []) : .init(signedIn: false, loaded: false, machines: []) // none while Cloud's release gate is closed
        })
    }
}

extension JoinedMachineStore {
    func paletteTargets(_ descriptors: [ActionDescriptor], next: any PaletteTargetSource) -> any PaletteTargetSource {
        let joined = Set(descriptors.filter { $0.paletteTargetSource == "joined" }.map(\.id))
        return JoinedMachineAction.allCases.reduce(next) { next, action in
            let id = ActionID(rawValue: "machine.joined.\(action.rawValue)")
            guard joined.contains(id) else { return next }
            return RefreshingPaletteTargetSource(kind: .machine, actions: [id], initial: paletteOptions(for: action), next: next) { [weak self] in guard let self else { return [] }; await refresh(); return paletteOptions(for: action) }
        }
    }
    func paletteOptions(for action: JoinedMachineAction) -> [PaletteTargetOption] { machines.filter { action.isAvailable(for: $0.state) }.map { PaletteTargetOption(id: $0.id, title: $0.name, subtitle: $0.hostname, symbol: "server.rack") } }
}
