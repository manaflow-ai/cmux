public import Foundation

/// One terminal tab of this Mac's daemon with what keeps its shell running, as the freeing tier reads it
/// (plans/cmux-next/sidebar-recents-and-freeing-DESIGN.md). ``DaemonParkableTerminals`` makes them.
public nonisolated struct DaemonTerminalFacts: Hashable, Sendable {
    /// The tab's surface id (what `park-tabs` takes).
    public var surface: String
    /// The workspace that holds it.
    public var workspace: String
    /// The workspace's newest sign of use; nil: none recorded.
    public var workspaceLastActive: Date?
    /// The workspace is pinned, runs something or needs attention.
    public var workspaceKept: Bool
    /// When the shell drew the prompt it sits at; nil: a command runs, or the shell sends no OSC 133.
    public var promptSince: Date?
    /// When the terminal last printed anything; nil: never.
    public var lastOutput: Date?
    /// An agent, or a program reporting its status (OSC 7501), runs in it.
    public var programReported: Bool
    /// It runs on this Mac (not an ssh or Cloud machine).
    public var local: Bool
    /// The shell already ended or the tab is already parked.
    public var ended: Bool
    /// A Claude Code or Codex TUI runs in it.
    public var runsAgent: Bool = false
    /// That agent is idle (no turn, nothing waits on the person) and its session id is recorded: showing the tab
    /// resumes it.
    public var agentResumable: Bool = false
    /// When the command that runs now started, quiet or interactive; nil: none runs, or the shell sends no OSC 133.
    public var commandSince: Date?
    /// That command is interactive (vim, htop, ssh, a REPL): relaunching it would lose its state.
    public var interactive: Bool = false

    public init(surface: String, workspace: String, workspaceLastActive: Date?, workspaceKept: Bool,
                promptSince: Date?, lastOutput: Date?, programReported: Bool, local: Bool, ended: Bool,
                runsAgent: Bool = false, agentResumable: Bool = false, commandSince: Date? = nil,
                interactive: Bool = false) {
        self.surface = surface
        self.workspace = workspace
        self.workspaceLastActive = workspaceLastActive
        self.workspaceKept = workspaceKept
        self.promptSince = promptSince
        self.lastOutput = lastOutput
        self.programReported = programReported
        self.local = local
        self.ended = ended
        self.runsAgent = runsAgent
        self.agentResumable = agentResumable
        self.commandSince = commandSince
        self.interactive = interactive
    }
}

/// Reads parkable terminal facts from this Mac's daemon and parks idle surfaces.
/// Implemented by `DaemonParkableTerminals` in `CmuxNextBridge`.
@MainActor
public protocol ParkableTerminalsSource: AnyObject {
    func terminals(in workspaces: Set<String>) -> [DaemonTerminalFacts]
    func park(_ surfaces: [String])
}
