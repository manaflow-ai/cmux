public import CmuxNextPages
public import CmuxNextSettings
public import Foundation
public import Observation
import CmuxNextCompat

/// Settings > Agents > "Use cmux in your terminal agents": cmux's MCP server (`cmux mcp serve`) in
/// the coding agents a person runs in a plain terminal (Claude Code, Codex, OpenCode, Gemini CLI,
/// Cursor, Qwen Code). The rows are the bundled CLI's `cmux --json mcp status`; the card's Connect
/// first shows `mcp install ID --dry-run`'s diff, and only the person's click on Connect in that
/// panel runs `mcp install ID…`; Disconnect runs `mcp uninstall ID`; Test runs `mcp verify ID`.
/// The CLI (cmux-tui `cli/setup/mcp_install.rs`) owns every read and write and every refusal (an
/// entry named cmux it did not write, a config it cannot read), so this type only relays.
@MainActor
@Observable
public final class SettingsTerminalAgentsMcp: PageProvider {
    public static let stateOp = "cmux.settings.terminalMcp.state"
    public static let runOp = "cmux.settings.terminalMcp.run"
    /// The command a person runs in a terminal instead.
    static let manualCommand = "cmux mcp install"
    /// The agent ids the CLI takes; a page cannot pass it anything else.
    static let agentIds: Set<String> = ["claude-code", "codex", "opencode", "gemini", "cursor", "qwen"]

    private(set) var loading = false
    /// `unavailable` (no bundled CLI) or `failed` (status did not answer).
    private(set) var problem: String?
    private(set) var server: JSONValue = .null
    private(set) var agents: [JSONValue] = []
    private(set) var previews: [String: JSONValue] = [:]
    private(set) var checks: [String: JSONValue] = [:]
    private(set) var errors: [String: String] = [:]
    private(set) var busy: String?

    @ObservationIgnored private let cli: @MainActor () async -> URL?
    @ObservationIgnored private let runCLI: @concurrent @Sendable (URL, [String]) async throws -> (Int32, Data, Data)
    @ObservationIgnored private var generation = 0

    public init(cli: @escaping @MainActor () async -> URL?,
                runCLI: @escaping @concurrent @Sendable (URL, [String]) async throws -> (Int32, Data, Data) = SettingsTerminalAgentsMcp.run) {
        self.cli = cli
        self.runCLI = runCLI
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case Self.stateOp: return state
        case Self.runOp: return try await run(params, context: context)
        default: throw PageError.unknownOp(op)
        }
    }

    /// The page's `cmux.settings.terminalMcp.state` (webviews/src/pages/settings/ops.ts `TerminalMcpState`).
    var state: JSONValue {
        [
            "loading": .bool(loading),
            "problem": problem.map(JSONValue.string) ?? .null,
            "server": server,
            "agents": .array(agents),
            "previews": .object(previews),
            "checks": .object(checks),
            "errors": .object(errors.mapValues(JSONValue.string)),
            "busy": busy.map(JSONValue.string) ?? .null,
            "manual": .string(Self.manualCommand),
        ]
    }

    /// One gesture: `refresh`, `preview` (`id`) and `verify` (`id`) only read; `install` (`ids`) and
    /// `uninstall` (`id`) change the person's agent configs and run only on their own click or key in
    /// the page, or a call they approved.
    func run(_ params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        let action = params["action"]?.stringValue ?? ""
        switch action {
        case "refresh":
            await refresh()
        case "preview", "verify":
            let id = try Self.agent(params["id"])
            guard let cli = await cli() else { throw PageError(code: "cmux.page.unavailable", message: "no cmux CLI") }
            if action == "verify" { checks[id] = .string("running") }
            // A new preview replaces the one shown: the page never confirms an older diff.
            if action == "preview", previews[id] != nil { previews[id] = nil }
            let argv = action == "preview" ? ["--json", "mcp", "install", id, "--dry-run"] : ["--json", "mcp", "verify", id]
            let reply = try? await awaitConcurrently({ try await runCLI(cli, argv) })
            let answer = reply.flatMap { try? JSONValue.parse($0.1) }
            if action == "preview" {
                let row = answer?["agents"]?.arrayValue?.first
                if let preview = row?["preview"], preview != .null {
                    previews[id] = preview
                    if errors[id] != nil { errors[id] = nil }
                } else {
                    if previews[id] != nil { previews[id] = nil }
                    errors[id] = Self.refusal(answer, id: id) ?? "The change could not be prepared."
                }
            } else {
                checks[id] = answer ?? ["ok": .bool(false), "tools": .number(0), "app": .bool(false), "ms": .number(0),
                                        "error": .string("The check did not answer.")]
            }
        case "install", "uninstall":
            guard context.userGesture || context.isConfirmedUser else {
                throw PageError(code: PageNativeOp.userOnlyCode, message: "\(action) needs a click in the page")
            }
            let ids: [String]
            if action == "install" {
                ids = try (params["ids"]?.arrayValue ?? []).map { try Self.agent($0) }
            } else {
                ids = [try Self.agent(params["id"])]
            }
            guard !ids.isEmpty else { throw PageError.invalidParams("ids must name at least one agent") }
            guard busy == nil else { throw PageError.invalidParams("another change is running") }
            guard let cli = await cli() else { throw PageError(code: "cmux.page.unavailable", message: "no cmux CLI") }
            busy = ids.count == 1 ? ids[0] : "all"
            defer { busy = nil }
            var writing = ids
            if action == "install" {
                // Writes only the change the person reviewed: an agent whose file changed since its
                // preview gets the new preview to review instead.
                let plan = try? await awaitConcurrently({ try await runCLI(cli, ["--json", "mcp", "install"] + ids + ["--dry-run"]) })
                let planned = plan.flatMap { try? JSONValue.parse($0.1) }?["agents"]?.arrayValue ?? []
                writing = ids.filter { id in
                    let now = planned.first(where: { $0["id"]?.stringValue == id })?["preview"]
                    guard let shown = previews[id], let now, now == shown else {
                        if let now, now != .null { previews[id] = now }
                        errors[id] = "The file changed since you reviewed it. Review the new change, then connect."
                        return false
                    }
                    return true
                }
                guard !writing.isEmpty else { return state }
            }
            let targets = writing
            let reply = try? await awaitConcurrently({ try await runCLI(cli, ["--json", "mcp", action] + targets) })
            let answer = reply.flatMap { try? JSONValue.parse($0.1) }
            for id in writing {
                if previews[id] != nil { previews[id] = nil }
                if checks[id] != nil { checks[id] = nil }
                errors[id] = answer == nil ? "cmux did not answer." : Self.refusal(answer, id: id)
            }
            await refresh()
            // The rows the write returned carry what it did (`changed`, `backup`, `detail`).
            for row in answer?["agents"]?.arrayValue ?? [] {
                guard let id = row["id"]?.stringValue, let index = agents.firstIndex(where: { $0["id"]?.stringValue == id })
                else { continue }
                agents[index] = row
            }
        default:
            throw PageError.invalidParams("unknown terminalMcp action \(action)")
        }
        return state
    }

    /// Reads `mcp status` again; only the newest read writes the rows.
    func refresh() async {
        guard let cli = await cli() else {
            agents = []
            problem = "unavailable"
            return
        }
        generation += 1
        let mine = generation
        loading = true
        let reply = try? await awaitConcurrently({ try await runCLI(cli, ["--json", "mcp", "status"]) })
        guard mine == generation else { return }
        loading = false
        guard let reply, let answer = try? JSONValue.parse(reply.1), let rows = answer["agents"]?.arrayValue else {
            problem = "failed"
            return
        }
        agents = rows
        server = answer["server"] ?? .null
        problem = nil
    }

    /// A page's agent id, only one the CLI takes.
    static func agent(_ value: JSONValue?) throws -> String {
        guard let id = value?.stringValue, agentIds.contains(id) else {
            throw PageError.invalidParams("id must be one of \(agentIds.sorted().joined(separator: ", "))")
        }
        return id
    }

    /// The CLI's refusal for `id` (`errors: ["<id>: <why>"]`), in its own words; nil for none.
    nonisolated static func refusal(_ answer: JSONValue?, id: String) -> String? {
        let prefix = "\(id): "
        for error in answer?["errors"]?.arrayValue ?? [] {
            if let text = error.stringValue, text.hasPrefix(prefix) { return String(text.dropFirst(prefix.count)) }
        }
        return nil
    }
}
