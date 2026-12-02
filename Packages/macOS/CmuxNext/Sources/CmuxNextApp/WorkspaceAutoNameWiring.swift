import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextWorkspaceNaming

/// The app's sources for workspace auto-naming (hq#1957, CmuxNextWorkspaceNaming).
@MainActor
struct WorkspaceAutoNameWiring {
    let services: AppServices
    /// The workspace of every tab asked about (a sidebar row's): its own incognito answer, not a lookup of each tab,
    /// which reads every tab list (TYPING UNDER LOAD F6). Nil: look each tab up.
    var workspace: WorkspaceModel?

    /// The front-tab reader over this app's setting, pages and terminals.
    var reader: WorkspaceAutoNameReader {
        let known: @MainActor (AppServices) -> Bool? = { [workspace] s in workspace.map { s.windows.isIncognito(workspace: $0) } }
        return WorkspaceAutoNameReader(
            enabled: { [weak services] in services?.settings?.snapshot.sidebarSections.autoNamesWorkspaces ?? true },
            isNewTabPage: { [weak services] tab in services.map { RestoredNewTabPages.shows(tab, in: $0.agentTabs) } ?? false },
            livePage: { [weak services] tab in services?.cache.existingBrowser(tab.id).map { ($0.tab.state.title, $0.tab.state.url) } },
            incognitoTitle: { [weak services] tab in services.flatMap { s -> String?? in known(s) ?? s.cache.browserTabs.isIncognitoTab(tab.id) ? .some(s.cache.incognitoDisplay(tab).title) : nil } },
            terminal: { [weak services] tab in services.map { TabMoves.nameInput(tab, services: $0, incognito: known($0)) } ?? .init(kind: .terminal, userName: nil, title: nil, pageTitle: nil, url: nil, cwd: nil) },
            hold: services.autoNameHold,
            allowsLegacyDefaults: { [weak services] workspace in
                services?.machines.daemon(holding: workspace).map { !$0.supports(DaemonCapability.workspaceNameSource.rawValue) } ?? true
            },
            homeShellTitle: { [weak services] in services?.machines.daemon(holding: $0).flatMap { MachineRegistry.homeNamesAccount($0.machineID) ? Strings.untitledTerminal : nil } }, onThisMac: { [weak services] in services?.machines.daemon(holding: $0)?.machineID == MachineRegistry.localID }, cloudStarts: services.cloudStartTitles, shown: { [weak services] tab in services.flatMap { CloudFrontedChats.shown(by: tab, services: $0) } })
    }

    func start(settings: SettingsController) {
        _ = startFollowing(settings: settings)
    }

    func startFollowing(settings: SettingsController? = nil) -> Task<Void, Never> {
        Task { [names = reader, weak services, weak settings] in
            await settings?.waitForLoad(atLeast: 1)
            await WorkspaceAutoNamer.follow(
                names: names, sources: { [weak services] in
                    services?.machines.daemons.map { .init(machineID: $0.machineID, store: $0.store) } ?? []
                },
                selection: { [weak services] workspace, pane in
                    guard let services, let window = services.windows.registry.value.owner(of: workspace.id) else { return nil }
                    return services.windows.controller(for: window)?.state.selection.selection(in: pane.id)
                },
                rename: { [weak services] store, target, name, maySend, onFailure in
                    let machineID = target.machineID
                    let generation = target.daemonGeneration
                    guard let key = target.workspace.key, let daemon = services?.machines.daemon(machine: machineID),
                          daemon.store === store, daemon.identity?.generation == generation else { return false }
                    let stillCurrent: @MainActor @Sendable () -> Bool = { [weak services, weak daemon] in
                        guard let daemon, services?.machines.daemon(machine: machineID) === daemon,
                              daemon.supports(DaemonCapability.workspaceNameSource.rawValue) else { return false }
                        return maySend()
                    }
                    daemon.send("auto-rename workspace", onFailure: { _ in onFailure() }) { connection in
                        guard await stillCurrent(), connection.identity?.generation == generation else {
                            await onFailure()
                            return
                        }
                        _ = try await connection.renameWorkspace(key, to: name, source: .auto,
                                                                  expectedNameRevision: target.nameRevision)
                    }
                    return true
                })
        }
    }
}
