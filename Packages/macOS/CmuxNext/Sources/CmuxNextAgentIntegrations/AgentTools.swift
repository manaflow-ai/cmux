public import Foundation

/// Whether agents cmux starts get cmux's tools: the settings key `agents.cmuxMcp`
/// (schemas/settings/source/agent-defaults.json). `on` is the default (cmux's tools come with the
/// app): each agent cmux starts (a Claude Code or Codex typed into a cmux terminal, the app's agent
/// chats) gets cmux's server, named `cmux`, through its launch (the `claude` and `codex` shims,
/// acpmux's session tools). Only an explicit `off` turns it off. cmux never writes an agent's own
/// config.
public enum AgentToolsChoice: String, Sendable, CaseIterable {
    case on, off

    /// The settings key's path.
    public static let path = ["agents", "cmuxMcp"]

    /// The choice a settings value means: only `"off"` is off; no value, or any other value
    /// (an old `"ask"` too), is the default `on`. cmux-tui's `AgentsCmuxMcp` reads it the same way.
    public init(settingsValue value: String?) {
        self = value == Self.off.rawValue ? .off : .on
    }
}

/// One coding agent cmux knows (`cmux setup mcp`'s `clients`: every agent in cmux's harness
/// registry, installed or not), whether it gets cmux's tools when cmux starts it, and the line a
/// person runs to give it cmux's server outside cmux.
public nonisolated struct AgentToolsAgent: Sendable, Equatable {
    public enum State: String, Sendable {
        /// Installed; it gets no cmux tools in cmux (the choice is `off`).
        case ready
        /// Started in cmux (its terminals, agent chats), it gets cmux's server.
        case terminals
        /// The report could not be read.
        case failed
        /// Not on this Mac.
        case notInstalled
        /// Installed, but its bridge refuses the MCP servers cmux gives a session.
        case noTools

        /// Whether the agent gets cmux's tools when cmux starts it.
        public var givesTools: Bool { self == .terminals }
    }

    /// The harness id (`claude`, `codex`, `gemini`, ...: `cmux setup mcp`'s client ids, also the
    /// page's agent marks).
    public let id: String
    /// The product's own name ("Claude Code"), never translated.
    public let name: String
    public let state: State
    /// The line that removes a `cmux` entry in this agent's own config that runs `cmux mcp serve`,
    /// used outside cmux (not this build's own manual line), when there is one: Settings names it
    /// and offers Remove, which only the person's click runs. Nil for none.
    public let leftover: String?
    /// Whether its CLI is on this Mac.
    public let installed: Bool
    /// True when cmux's tools reach it only in cmux's agent chats, not typed into a terminal.
    public let chatsOnly: Bool
    /// The line a person runs to give it cmux's server outside cmux (its own `mcp add`); nil when
    /// its CLI has none (`manualNote` says why).
    public let manual: String?
    /// Why it has no manual line, in the CLI's words.
    public let manualNote: String?

    public init(id: String, name: String, state: State, leftover: String? = nil, installed: Bool = true,
                chatsOnly: Bool = false, manual: String? = nil, manualNote: String? = nil) {
        self.id = id
        self.name = name
        self.state = state
        self.leftover = leftover
        self.installed = installed
        self.chatsOnly = chatsOnly
        self.manual = manual
        self.manualNote = manualNote
    }
}

public nonisolated extension AgentToolsAgent {
    /// Every agent of a `cmux --json setup mcp` report (stdout, also of a failed run), installed
    /// or not: `terminals` gets cmux's tools in cmux, `failed` could not be read, `no_tools` never
    /// gets them, one not installed is `notInstalled`, any other state is ready. Nil for no report.
    static func agents(setupReport data: Data) -> [AgentToolsAgent]? {
        guard let body = report(data), let clients = body["clients"] as? [[String: Any]] else { return nil }
        return clients.compactMap { client in
            guard let id = client["id"] as? String else { return nil }
            let installed = client["installed"] as? Bool == true
            let name = client["name"] as? String ?? id
            let state: State = switch client["state"] as? String {
            case _ where !installed: .notInstalled
            case "terminals": .terminals
            case "failed": .failed
            case "no_tools": .noTools
            default: .ready
            }
            let leftover = (client["leftover"] as? [String: Any])?["remove"] as? String
            return AgentToolsAgent(id: id, name: name, state: state, leftover: leftover, installed: installed,
                                   chatsOnly: client["in_cmux"] as? String == "chats",
                                   manual: client["manual"] as? String, manualNote: client["manual_note"] as? String)
        }
    }

    /// The report's `manual.commands`: the lines a person runs themselves to use cmux's tools in
    /// agents started outside cmux (cmux never runs them). Empty for none or no report.
    static func manualCommands(setupReport data: Data) -> [String] {
        (report(data)?["manual"] as? [String: Any])?["commands"] as? [String] ?? []
    }

    private static func report(_ data: Data) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["clients"] == nil ? (object["details"] as? [String: Any]) ?? object : object
    }
}

/// What Settings' cmux Tools card reads and runs that only the App has: the setting, and the bundled
/// CLI's `cmux setup mcp` report (the same code a person or an agent runs in a terminal). Nothing
/// here writes an agent's own config.
@MainActor
public protocol AgentToolsSource: AnyObject {
    /// The answer in the settings file now.
    func agentToolsChoice() -> AgentToolsChoice
    /// Writes the answer through the settings owner; returns once the file has it, true when it did
    /// (false: no settings owner, or the write was refused).
    func setAgentToolsChoice(_ choice: AgentToolsChoice) async -> Bool
    /// The installed coding agents and whether each gets cmux's tools in cmux (`cmux setup mcp`,
    /// which writes nothing). Empty when none is installed or the CLI did not answer.
    func agentToolsAgents() async -> [AgentToolsAgent]
    /// One `cmux setup mcp` run: every agent cmux knows (installed or not, each with its own manual
    /// line) and the installed agents' manual lines. Nil when the CLI did not answer.
    func agentToolsReport() async -> AgentToolsReport?
    /// Takes out the `cmux` entry in agent `id`'s own config that runs `cmux mcp serve` (`cmux setup
    /// mcp --remove ID`), on the person's click only.
    func removeLeftoverEntry(_ id: String) async -> AgentToolsRemoval
}

/// What Remove did: the entry is gone (or there was none), cmux kept it because it holds settings it
/// could not put back (the CLI's `user_action.text`, which names them, never their values), or the
/// run failed.
public nonisolated enum AgentToolsRemoval: Sendable, Equatable {
    case removed
    case kept(String)
    case failed
}

/// One `cmux setup mcp` report: every agent cmux knows (installed or not) and the installed ones'
/// manual lines.
public nonisolated struct AgentToolsReport: Sendable, Equatable {
    public let agents: [AgentToolsAgent]
    public let manual: [String]

    public init(agents: [AgentToolsAgent], manual: [String]) {
        self.agents = agents
        self.manual = manual
    }
}

nonisolated extension AgentToolsRemoval {
    /// From `cmux setup mcp --remove ID`'s report: `changed` or `ok` removed it (or there was
    /// none); `needs_user` kept it, with the text that says why.
    public init(removeReport data: Data) {
        guard let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            self = .failed
            return
        }
        switch report["state"] as? String {
        case "changed", "ok": self = .removed
        case "needs_user":
            let text = (report["user_action"] as? [String: Any])?["text"] as? String
            self = .kept(text ?? "")
        default: self = .failed
        }
    }
}

public extension AgentToolsSource {
    func agentToolsReport() async -> AgentToolsReport? {
        AgentToolsReport(agents: await agentToolsAgents(), manual: [])
    }

    func removeLeftoverEntry(_ id: String) async -> AgentToolsRemoval { .failed }
}
