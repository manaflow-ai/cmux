import Foundation

/// Fields shared by new-tab / split / new-pane / new-pane-right.
///
/// `cwd` and `env` (`terminal-env-v1`) reach `new-tab` and `split`; with
/// `terminal-placement-env-v1` also `new-pane` and `new-pane-right`, which
/// otherwise ignore both. `argv`, `command`, and `name` are accepted by
/// `create-terminal` only; these four commands ignore them.
public struct SpawnOptions: Sendable, Hashable {
    public var cwd: String?
    public var size: CellSize?
    public var argv: [String]?
    public var command: String?
    public var name: String?
    /// Extra environment for the new terminal's child only. The daemon
    /// stores it with the creation receipt on disk, so never pass secrets;
    /// nil lets `DaemonConnection` send `TerminalEnvironment`'s allowlist.
    public var env: [String: String]?
    /// The workspace of the pane the terminal opens in. Not sent: with it,
    /// the new shell gets `CMUX_WORKSPACE_ID` (DaemonConnection+Placement).
    public var workspace: WorkspaceKey?
    /// `true` keeps the terminal alive after its last tab closes
    /// (`terminal-reap-v1`); nil or false lets the daemon end it after the
    /// reap grace period. Only terminals created on purpose to outlive
    /// their tab (a CLI `--keep` spawn) set it.
    public var keep: Bool?
    /// Caller-chosen host id (`terminal-placement-env-v1`). Set by
    /// `DaemonConnection`, which also names it in `env`; callers leave it nil.
    public var terminalID: TerminalID?
    /// Arguments for the terminal's shell (`terminal-shell-args-v1`): Ghostty's
    /// argv-based shell integration. Set by `DaemonConnection` from `env`
    /// (`GhosttyShellIntegration.shellArguments(for:)`); callers leave it nil.
    public var shellArgs: [String]?
    /// Client-minted public ids of a new pane and its tab (`split-client-keys-v1`); only
    /// `split`, `new-pane` and `new-pane-right` send them. Dropped by `DaemonConnection` for a
    /// daemon without the capability.
    public var paneID: String?
    public var tabID: String?
    /// Client-minted public id of the split a `split` makes (`split-client-split-id-v1`); only
    /// `split` sends it. Dropped by `DaemonConnection` for a daemon without the capability.
    public var splitID: String?
    /// The split the new pane wraps whole (`split-around-v1`, Insert New at a divider); only `split` sends it,
    /// and only to a daemon that serves it (the caller checks).
    public var around: SplitID?
    /// Where a new terminal tab lands in its pane's strip (`tab-create-place-v1`); only `new-tab` sends it
    /// (with a non-nil `pane`), and `DaemonConnection.newTab` drops it for older daemons.
    public var place: TabPlace?
    /// Creation transaction echoed on `tab-added` and named by `place.after_creation` (`tab-create-place-v1`);
    /// only `new-tab` sends it (with a non-nil `pane`), and `DaemonConnection.newTab` drops it for older daemons.
    public var transaction: ClientTransactionID?

    public init(cwd: String? = nil, size: CellSize? = nil, argv: [String]? = nil, command: String? = nil, name: String? = nil,
                env: [String: String]? = nil, workspace: WorkspaceKey? = nil, keep: Bool? = nil) {
        self.workspace = workspace
        self.cwd = cwd
        self.size = size
        self.argv = argv
        self.command = command
        self.name = name
        self.env = env
        self.keep = keep
    }

    /// Drops what a daemon does not serve: the caller-chosen terminal id
    /// (`terminal-placement-env-v1`), the client-minted pane and tab ids
    /// (`split-client-keys-v1`) and split id (`split-client-split-id-v1`).
    mutating func drop(callerTerminal: Bool, clientKeys: Bool, clientSplitID: Bool) {
        if callerTerminal { terminalID = nil }
        if clientKeys {
            paneID = nil
            tabID = nil
        }
        if clientSplitID { splitID = nil }
    }

    enum CodingKeys: String, CodingKey {
        case cwd, cols, rows, argv, command, name, env, keep, terminalID
        case shellArgs = "shell_args"
        case paneID, tabID, splitID, around, place, transaction
    }
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(cwd, forKey: .cwd)
        try c.encodeIfPresent(size?.cols, forKey: .cols)
        try c.encodeIfPresent(size?.rows, forKey: .rows)
        try c.encodeIfPresent(argv, forKey: .argv)
        try c.encodeIfPresent(command, forKey: .command)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(env, forKey: .env)
        try c.encodeIfPresent(keep, forKey: .keep)
        try c.encodeIfPresent(terminalID, forKey: .terminalID)
        try c.encodeIfPresent(shellArgs, forKey: .shellArgs)
        try c.encodeIfPresent(paneID, forKey: .paneID)
        try c.encodeIfPresent(splitID, forKey: .splitID)
        try c.encodeIfPresent(tabID, forKey: .tabID)
        try c.encodeIfPresent(around, forKey: .around)
        try c.encodeIfPresent(place, forKey: .place)
        try c.encodeIfPresent(transaction, forKey: .transaction)
    }
}
