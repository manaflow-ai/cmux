import CmuxNextBridge; import CmuxNextDaemon; import CmuxNextDaemonService; import CmuxNextSettings; import CmuxNextTabs; public import CmuxNextWorkspaceNaming

/// The app's sources for workspace auto-naming (hq#1957, CmuxNextWorkspaceNaming).
@MainActor
struct WorkspaceAutoNameWiring {
    let services: AppServices
    var workspace: WorkspaceModel?

    var reader: WorkspaceAutoNameReader {
        let known: @MainActor (AppServices) -> Bool? = { [workspace] s in workspace.map { s.windows.isIncognito(workspace: $0) } }
        return WorkspaceAutoNameReader(
            enabled: { [weak services] in services?.settings?.loaded(\.sidebarSections.autoNamesWorkspaces) ?? true },
            isNewTabPage: { [weak services] tab in services.map { RestoredNewTabPages.shows(tab, in: $0.agentTabs) } ?? false },
            livePage: { [weak services] tab in services?.cache.existingBrowser(tab.id).map { ($0.tab.state.title, $0.tab.state.url) } },
            incognitoTitle: { [weak services] tab in services.flatMap { s -> String?? in known(s) ?? s.cache.browserTabs.isIncognitoTab(tab.id) ? .some(s.cache.incognitoDisplay(tab).title) : nil } },
            terminal: { [weak services] tab in services.map { TabMoves.nameInput(tab, services: $0, incognito: known($0)) } ?? .init(kind: .terminal, userName: nil, title: nil, pageTitle: nil, url: nil, cwd: nil) },
            bridge: .live(), hold: services.autoNameHold,
            allowsLegacyDefaults: { [weak services] workspace in services?.machines.daemon(holding: workspace).map { !$0.supports(DaemonCapability.workspaceNameSource.rawValue) } ?? true },
            homeShellTitle: { [weak services] in services?.machines.daemon(holding: $0).flatMap { MachineRegistry.homeNamesAccount($0.machineID) ? Strings.untitledTerminal : nil } }, onThisMac: { [weak services] in services?.machines.daemon(holding: $0)?.machineID == MachineRegistry.localID })
    }

    func start(settings: SettingsController) {
        let daemons: @MainActor () -> [any WorkspaceNamingDaemon] = { [weak services] in services?.machines.daemons ?? [] }
        let namer = WorkspaceAutoNamer(names: reader, daemons: daemons) { [weak services] workspace, pane in
            guard let services, let window = services.windows.registry.owner(ofWorkspace: workspace.id) else { return nil }
            return services.windows.controller(for: window)?.state.selection.selection(in: pane.id)
        }
        let labels = WorkspaceLabelPublisher(daemons: daemons) { [weak services] in services?.shownWorkspaceName($0) ?? $0.displayName }
        for run in [namer.run, labels.run] { Task { [weak settings] in await settings?.waitForLoad(atLeast: 1); await run() } }
    }
}

extension DaemonService: WorkspaceNamingDaemon {}
extension WorkspaceNamingBridge {
    static func live(turns: AgentTurnStateStore = .shared, sidebar: SidebarMapping = .shared) -> WorkspaceNamingBridge {
        WorkspaceNamingBridge(activityChat: { s, limit in (turns.namesAreRemote(s) ? nil : turns.generatedTitle(for: s), Array(turns.timeline(for: s).events.reversed().lazy.filter { $0.kind == .prompt }.compactMap(\.text).prefix(limit).reversed())) }, sessionName: { turns.sessionName(for: $0) }, displayName: { turns.displayName(for: $0) }, formerNames: { turns.formerNames(for: $0) }, namesAreRemote: { turns.namesAreRemote($0) }, detailPrompt: { turns.detail(for: $0)?.prompt }, generatedTitle: { turns.generatedTitle(for: $0) }, title: { turns.title(for: $0) }, promptGist: { AgentTurnStates.promptGist($0, requiringTitleHeader: $1) }, isSessionNamed: { SidebarMapping.isSessionNamed($0, sessionName: $1, displayName: $2, formerSessionNames: $3) }, isFormerSessionName: { SidebarMapping.isFormerSessionName($0, sessionName: $1, displayName: $2, formerSessionNames: $3) }, agentRowTitle: { SidebarMapping.agentRowTitle(workspaceTitle: $0, workspaceName: $1, workspaceNameSource: $2, workspaceNameRevision: $3, explicitWorkspaceTitle: $4, sessionName: $5, displayName: $6, formerSessionNames: $7, chatTitle: $8, explicitChatTitle: $9, taskSummary: $10) }, shortSessionName: { SidebarMapping.shortSessionName($0) }, faceTab: { sidebar.faceTabs($0, selectedTab: $1, newTabPages: $2).face }, frontTab: { sidebar.frontTab($0, selectedTab: $1) }, homeShellName: { SidebarMapping.homeShellName($0, workspace: $1, label: $2, face: $3, home: $4 ? sidebar.home : nil) })
    }
}
