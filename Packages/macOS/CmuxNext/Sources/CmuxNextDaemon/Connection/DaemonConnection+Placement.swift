import Foundation

/// New terminals that know where they run.
///
/// Agent hooks and the `cmux` CLI inside a terminal read
/// `CMUX_WORKSPACE_ID` and `CMUX_SURFACE_ID` (the old app's ids: the
/// workspace key and the terminal id in UUID form), plus the app's launch
/// identity (`CMUX_TAG`, `CMUX_SOCKET_PATH`) from the environment provider.
///
/// With `terminal-placement-env-v1` the client picks the terminal id, names
/// it in `env`, and sends one `new-tab`, `split`, `new-pane`, or
/// `new-pane-right` with `terminal_id`: the tab appears only in its target
/// pane and the shell starts knowing its id. Older daemons with
/// `terminal-env-v1` take the two-step fallback (`create-terminal` with a
/// reserved id, then `move-tab`/`move-tab-to-split`, which briefly shows the
/// tab in the workspace's active pane); without either the plain command runs.
extension DaemonConnection {
    enum Placement: Sendable {
        case tab(PaneID)
        case split(PaneID, SplitDirection)
    }

    /// Placement keys for a terminal with id `terminal` in `workspace`.
    public static func placementEnvironment(workspace: WorkspaceKey, terminal: TerminalID) -> [String: String] {
        placementEnvironment(workspace: Optional(workspace), terminal: terminal)
    }

    /// Placement keys; `CMUX_WORKSPACE_ID` only when the workspace is known. The ids are in the old
    /// app's form (uppercase 8-4-4-4-12), as cmux-app-workspace-creation `env.rs` gives them
    /// (op `workspace_creation_placement_env`).
    public static func placementEnvironment(workspace: WorkspaceKey?, terminal: TerminalID) -> [String: String] {
        struct Request: Encodable { var workspace: String?, terminal: String }
        struct Reply: Decodable { var env: [String: String] }
        let request = Request(workspace: workspace?.rawValue, terminal: terminal.rawValue)
        return WorkspaceCreationFFI.call("placement_env", request, as: Reply.self)?.env
            ?? ["CMUX_SURFACE_ID": terminal.rawValue, "CMUX_PANEL_ID": terminal.rawValue]
    }

    var supportsPlacementEnv: Bool { identity?.supports(DaemonCapability.terminalPlacementEnv.rawValue) == true }

    /// `options` for one daemon: `keep` only where `terminal-reap-v1` is
    /// served, and a caller `terminalID` only with `terminal-placement-env-v1`.
    func served(_ options: SpawnOptions) -> SpawnOptions {
        var options = options
        if identity?.supports(DaemonCapability.terminalReap.rawValue) != true { options.keep = nil }
        options.drop(callerTerminal: !supportsPlacementEnv, clientKeys: identity?.supports(DaemonCapability.splitClientKeys.rawValue) != true,
                     clientSplitID: identity?.supports(DaemonCapability.splitClientSplitID.rawValue) != true, splitSizingPolicy: identity?.supports(DaemonCapability.splitSizingPolicy.rawValue) != true)
        return options
    }

    /// Single-command placement (`terminal-placement-env-v1`): a fresh
    /// terminal id, named in `env` next to the provider's environment.
    func placed(_ options: SpawnOptions) async -> SpawnOptions {
        var options = served(options)
        let terminal = options.terminalID ?? TerminalID.generate()
        var env = await terminalEnvironment(options.env) ?? [:]
        env.merge(Self.placementEnvironment(workspace: options.workspace, terminal: terminal)) { _, placement in placement }
        options.terminalID = terminal
        options.env = env
        return options
    }

    /// Fills in the terminal id a caller chose when the reply omits it.
    static func created(_ reply: SurfaceCreated, options: SpawnOptions) -> SurfaceCreated {
        var reply = reply
        if reply.terminalID == nil { reply.terminalID = options.terminalID }
        return reply
    }

    /// Two-step fallback for daemons with `terminal-env-v1` but not
    /// `terminal-placement-env-v1`: creates the terminal with a reserved id
    /// and moves it into place. Returns nil when the caller named no
    /// workspace or the daemon lacks `terminal-env-v1` (the caller then
    /// sends the plain command).
    func spawnPlacedByMove(_ options: SpawnOptions, into placement: Placement) async throws -> SurfaceCreated? {
        guard let workspace = options.workspace, identity?.supports(DaemonCapability.terminalEnv.rawValue) == true else { return nil }
        let options = served(options)
        let terminal = TerminalID.generate()
        var env = await terminalEnvironment(options.env) ?? [:]
        env.merge(Self.placementEnvironment(workspace: workspace, terminal: terminal)) { _, placement in placement }
        let created = try await request(CreateTerminalRequest(
            workspace: .key(workspace), cwd: options.cwd, size: options.size, terminalID: terminal, env: env,
            keep: options.keep, mutation: mutation()))
        guard let surface = created.surface else { throw DaemonError.malformedResponse("create-terminal returned no surface") }
        switch placement {
        case .tab(let pane):
            // create-terminal appends to the workspace's active pane; the end
            // of the target pane is past its last index (clamped).
            if created.pane != pane { _ = try await moveTab(surface, to: pane, index: Self.appendIndex) }
            return SurfaceCreated(surface: surface, terminalID: created.terminalID, terminalIncarnation: created.terminalIncarnation)
        case .split(let pane, let direction):
            let moved = try await moveTabToSplit(surface, pane: pane, edge: direction == .right ? .right : .bottom)
            return SurfaceCreated(surface: moved.surface ?? surface, terminalID: created.terminalID,
                                  terminalIncarnation: created.terminalIncarnation)
        }
    }

    /// New terminal tab at the end of `pane` whose program is `argv`, not a shell: `create-terminal`, the one
    /// command that runs an argv (`new-tab` takes none), which lands in `workspace`'s active pane, then a move when
    /// that is another pane. Nothing is typed, so the terminal shows only the program's own output, starts named
    /// `name`, and ends when the program does.
    public func newTab(running argv: [String], name: String?, in pane: PaneID, workspace: WorkspaceKey, cwd: String? = nil,
                       size: CellSize? = nil) async throws -> SurfaceCreated {
        let created = try await createTerminal(in: workspace, cwd: cwd, argv: argv, name: name, size: size)
        guard let surface = created.surface else { throw DaemonError.malformedResponse("create-terminal returned no surface") }
        if created.pane != pane { _ = try await moveTab(surface, to: pane, index: Self.appendIndex) }
        return SurfaceCreated(surface: surface, terminalID: created.terminalID, terminalIncarnation: created.terminalIncarnation)
    }

    /// `move-tab` index meaning "after the last tab" (the daemon clamps).
    static let appendIndex = 1 << 20
}

extension DaemonConnection {
    /// A terminal whose shell runs `command` (`$SHELL -lc`, `create-terminal`'s `command`), moved into a new pane
    /// under `pane` of workspace `key` (`move-tab-to-split`, bottom edge, the new pane takes the lower half). Its
    /// environment is the app's (the provider's) with `env` on top and its placement keys. `split` and `new-tab`
    /// take no command, so this is the Dock sidebar's way to start a control's tool in its own pane (cmux#74660).
    /// Returns the terminal's tab and the pane it lands in.
    public func newCommandPane(below pane: PaneID, in key: WorkspaceKey, command: String, cwd: String?,
                               env: [String: String]) async throws -> (surface: SurfaceID, pane: PaneID?) {
        // `terminal-env-v1` carries the command (the startup line reads it from the environment).
        guard identity?.supports(DaemonCapability.terminalEnv.rawValue) == true else {
            throw DaemonError.malformedResponse("this daemon cannot start a Dock control (no terminal-env-v1)")
        }
        let terminal = TerminalID.generate()
        var environment = await terminalEnvironment(nil) ?? [:]
        environment.merge(env) { _, own in own }
        environment.merge(Self.placementEnvironment(workspace: key, terminal: terminal)) { _, placement in placement }
        let created = try await createTerminalWaitingForStart(CreateTerminalRequest(
            workspace: .key(key), command: command, cwd: cwd, terminalID: terminal, env: environment, mutation: mutation()))
        guard let surface = created.surface else { throw DaemonError.malformedResponse("create-terminal returned no surface") }
        let moved = try await moveTabToSplit(surface, pane: pane, edge: .bottom)
        return (moved.surface ?? surface, moved.pane)
    }
}
