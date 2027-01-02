public import CmuxNextAgentPane
public import CmuxNextDaemon
public import CmuxNextDaemonService

/// Folder-resolution rules for a new terminal opened beside a tab or New Tab page
/// (`docs/cmux-next/new-terminal-folder.md`). Kept in `CmuxNextAppCore` so policy logic stays
/// outside `CmuxNextApp` (SW14).
public struct NewTerminalFolderPolicy {
    public init() {}
    /// Ghostty's `working-directory` for a new tab or split in `pane` on `daemon` when nothing
    /// named or inherited a folder and the workspace holds no terminal tab for the daemon's
    /// resolver to inherit from (`docs/cmux-next/new-terminal-folder.md` step 4). Nil when the
    /// workspace holds a terminal tab (so the daemon's `new_terminal_cwd` wins), on another
    /// machine, or when Ghostty's `working-directory` is unset or `inherit`.
    @MainActor public static func fallbackFolder(
        in pane: PaneModel,
        on daemon: DaemonService,
        configuredFolder: () -> String?
    ) -> String? {
        guard daemon.isLocal else { return nil }
        let workspace = daemon.store.workspace(containing: pane.handle)
        let hasTerminal = workspace?.screens.contains { screen in
            screen.panes.contains { $0.tabs.contains { $0.kind == .pty } }
        } ?? pane.tabs.contains { $0.kind == .pty }
        guard !hasTerminal else { return nil }
        return configuredFolder()
    }

    /// The folder a new terminal inherits from a tab or the window/workspace trail: an explicit
    /// agent-home pick stops inheritance (returns `nil`), otherwise the tab's own folder wins
    /// before consulting the trail.
    @MainActor public static func inheritedFolder(
        pickedAgentHome: Bool,
        tabFolder: () -> String?,
        trailFolder: () -> String?
    ) -> String? {
        guard !pickedAgentHome else { return nil }
        return tabFolder() ?? trailFolder()
    }

    /// The folder a plain create on this Mac that inherits `inherited` starts in (``WorkspaceSpawn/startFolder(roomFolder:local:daemonDefault:)``):
    /// what the workspace made ahead of Cmd-N is given, so it is the folder the press gives.
    public static func nextWorkspaceFolder(inherited: String?, roomFolder: String?, daemonDefault: String?) -> String? {
        var spawn = WorkspaceSpawn()
        spawn.inheritedCwd = inherited
        return spawn.startFolder(roomFolder: roomFolder, local: true, daemonDefault: daemonDefault)
    }

    /// Filters a New Tab page's folder for terminal inheritance on this Mac: home (`~`), paths
    /// above it, and agent-home folders are dropped so they do not shadow window inheritance,
    /// daemon `new_terminal_cwd`, or Ghostty's `working-directory`.
    public nonisolated static func localPageFolder(_ cwd: String?, agentHomes: AgentHome? = nil) -> String? {
        cwd.flatMap { AgentHome.isHomeOrAbove($0) || agentHomes?.contains($0) == true ? nil : $0 }
    }

    /// The folder a New Tab page opened beside a live New Tab page starts with (Cmd-D, Cmd-Shift-D, Cmd-T beside
    /// it; cmux#82720): the source page's exact folder (`exact`, its ``AgentPaneModel/terminalFolder``), else the
    /// project folder its own context names (`pageCwd`). A page with no project folder (home, above it, agent-home)
    /// gives none, so the new page starts on the same default the source page shows and its terminals keep
    /// Ghostty's `working-directory` and the daemon's default. Never the trail: it names whatever terminal or chat
    /// was focused last (another workspace's, once a workspace holding only New Tab pages holds no work).
    public nonisolated static func besidePage(exact: String?, pickedAgentHome: Bool, pageCwd: String?, agentHomes: AgentHome? = nil) -> String? {
        exact ?? (pickedAgentHome ? nil : localPageFolder(pageCwd, agentHomes: agentHomes))
    }

    /// Resolves a local agent tab's folder for inheritance (Cmd-D / Cmd-Shift-D split, Cmd-T,
    /// new terminal): an explicit agent-home pick stops inheritance (returns `nil`), otherwise
    /// the live view's `terminalFolder` wins and falls back to `localPageFolder(pageCwd)` when
    /// the view has no folder yet.
    public nonisolated static func resolvedAgentTabFolder(
        pickedAgentHome: Bool,
        viewFolder: String?,
        pageCwd: String?,
        agentHomes: AgentHome? = nil
    ) -> String? {
        guard !pickedAgentHome else { return nil }
        return viewFolder ?? localPageFolder(pageCwd, agentHomes: agentHomes)
    }

    /// The start folder for a terminal opened via a new workspace's first New Tab page handler:
    /// an explicit request folder wins, an explicit agent-home pick returns `nil`, otherwise
    /// `pageCwd` -> `uninherited` -> `inherited` -> `tabCwd`.
    @MainActor public static func resolvedFirstPageCwd(
        explicit: String?,
        pageCwd: String?,
        pickedAgentHome: Bool,
        uninherited: () -> String?,
        inherited: () -> String?,
        tabCwd: String?
    ) -> String? {
        if let explicit { return explicit }
        guard !pickedAgentHome else { return nil }
        return pageCwd ?? uninherited() ?? inherited() ?? tabCwd
    }
}
