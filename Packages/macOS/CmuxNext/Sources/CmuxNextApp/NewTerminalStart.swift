import CmuxNextAppCore
import CmuxNextDaemon
import CmuxNextTerminal

/// Where a person's new terminal starts when no folder was named
/// (NEW-TERMINAL-INHERITS-CWD, cx-zld). By default it inherits: the caller
/// passes the focused terminal's folder or nothing, and the daemon's
/// new-terminal resolver decides. Ghostty's `window-`, `tab-` or
/// `split-inherit-working-directory = false` turns that off for its kind: the terminal starts
/// in Ghostty's `working-directory`, else home (docs/cmux-next/new-terminal-folder.md). Only on
/// this Mac's daemon: a terminal of another machine keeps its own folder rules.
enum NewTerminalStart {
    /// A new terminal's folder when none is named or inherited: Ghostty's `working-directory` on this Mac, else the daemon's default.
    @MainActor static func defaultFolder(on daemon: DaemonService) -> String? { GhosttyRuntime.shared.defaultTerminalFolder(local: daemon.isLocal, fallback: daemon.defaultCwd) }
    /// The start folder of a new terminal of `kind` whose caller named none,
    /// opened on `daemon` beside `tab`: nil while it inherits, else the home folder.
    @MainActor static func uninherited(_ kind: GhosttyWorkingDirectoryInheritance.Kind, services: AppServices, daemon: DaemonService, besides tab: TabModel?) -> String? { daemon === services.daemon && tab?.kind != .remoteTerminal ? GhosttyRuntime.shared.workingDirectoryInheritance.uninheritedStart(kind) : nil }
    /// Whether a new terminal of `kind` inherits the focused terminal's folder (the config key).
    @MainActor static func inherits(_ kind: GhosttyWorkingDirectoryInheritance.Kind) -> Bool { GhosttyRuntime.shared.workingDirectoryInheritance.inherits(kind) }
    /// The folder a new terminal inherits from `tab`, the tab the person works in. Callers apply ``uninherited`` first.
    @MainActor static func folder(of tab: TabModel?, services: AppServices) -> String? { tab.flatMap { $0.kind == .pty ? $0.cwd : services.agentTabs.terminalFolder(of: $0.id, machine: services.agentTabs.daemonListing($0)?.machineID) } }
    /// The folder a new terminal or agent chat opened beside `tab` in `pane` inherits (NEW-WORK-INHERITS-CONTEXT).
    @MainActor static func inherited(besides tab: TabModel?, in pane: PaneModel?, services: AppServices) -> String? { NewTerminalFolderPolicy.inheritedFolder(pickedAgentHome: tab.map { $0.kind != .pty && services.agentTabs.pickedAgentHome(of: $0.id, machine: services.agentTabs.daemonListing($0)?.machineID) } == true, tabFolder: { folder(of: tab, services: services) }, trailFolder: { services.inheritedWork(besides: tab, in: pane, kinds: [.terminal, .chat]) { folder(of: $0, services: services) } }) }
    /// The folder a person's Cmd-N pressed in `window` now starts in (`newWorkspace`, `WorkspaceSpawner.shown`): the workspace made ahead of the key takes it, so the press changes no folder of its page.
    @MainActor static func nextWorkspaceFolder(in window: WindowController, services: AppServices) -> String? { NewTerminalFolderPolicy.nextWorkspaceFolder(inherited: inherits(.window) ? window.focusedPane.flatMap { $0.daemon === services.daemon ? inherited(besides: $0.selectedTab, in: $0.pane, services: services) : nil } : nil, roomFolder: services.machines.local.store.profile(window.state.profileID)?.defaults?.cwd, daemonDefault: defaultFolder(on: services.daemon)) }
    /// Ghostty's `working-directory` when `pane`'s workspace holds no terminal tab for the daemon to inherit from.
    @MainActor static func fallbackFolder(in pane: PaneModel, on daemon: DaemonService, configuredFolder: () -> String? = { GhosttyRuntime.shared.defaultTerminalFolder(local: true, fallback: nil) }) -> String? { NewTerminalFolderPolicy.fallbackFolder(in: pane, on: daemon, configuredFolder: configuredFolder) }
}
