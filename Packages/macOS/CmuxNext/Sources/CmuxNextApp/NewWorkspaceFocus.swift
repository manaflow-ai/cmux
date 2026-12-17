import CmuxNextActions
import CmuxNextDaemon

// `NewWorkspaceFocus`, `NewWorkspaceDecision`, its `Facts` and `TabFacts` are Rust's (cmux-tui/crates/cmux-app-workspace-creation,
// `new_workspace.rs`, op `workspace_creation_new_workspace`), generated at build time from
// cmux-tui/bindings/codegen/swift_ffi/workspace_creation.json. The window lookups, the Cloud route and the create
// itself stay in Swift.
extension NewWorkspaceDecision {
    /// The decisions for `spawn` and `facts`; with no answer, the plain create: shown unless `focus` is false,
    /// in a picked window, holding no keys.
    @MainActor init(_ spawn: WorkspaceSpawn, facts: Facts) {
        var bridged = spawn; _ = bridged.workStyle(terminals: facts.terminalFirst)
        if let decision = WorkspaceCreationFFI.call("new_workspace", Request(spawn: Spawn(bridged), facts: facts), as: Self.self) { self = decision; return }
        self = Self(fallback: spawn, facts: facts)
    }

    @MainActor init(fallback spawn: WorkspaceSpawn, facts: Facts) {
        let shows = facts.focus ?? true; byPerson = (facts.runOrigin ?? facts.origin) == ActionOrigin.user.rawValue
        opensNewTabPage = byPerson && spawn.opensNewTabPage && !facts.terminalFirst
        focus = NewWorkspaceFocus(shows: shows, activatesApp: shows && facts.activate == true)
        (inheritsCwd, picksTarget, opensPage, holdsPageKeys, holdsTerminalKeys, quiet) = (false, true, false, false, false, false)
        refusal = facts.hasMachine && !facts.machineConnected ? WorkspaceVerbStrings.machineNotConnected : nil
    }

    /// The parts of `WorkspaceSpawn` the decisions read.
    private nonisolated struct Spawn: Encodable {
        var opensNewTabPage: Bool
        var command: String?
        var hasFirstChat: Bool
        var firstSession: String?

        @MainActor init(_ spawn: WorkspaceSpawn) {
            opensNewTabPage = spawn.opensNewTabPage
            command = spawn.command
            hasFirstChat = spawn.firstChat != nil
            firstSession = spawn.firstSession
        }
    }

    private nonisolated struct Request: Encodable {
        var spawn: Spawn
        var facts: Facts
    }
}

extension NewWorkspaceDecision.TabFacts {
    /// The agent tab facts of the daemon the workspace is born on.
    @MainActor init(_ tabs: AgentTabStore, on daemon: DaemonService) {
        self.init()
        canHostChat = tabs.canHostChat
        hasLocalHost = tabs.localHost != nil
        holdsTabs = tabs.holdsTabs(daemon)
        daemonIsLocal = daemon.isLocal
    }
}
