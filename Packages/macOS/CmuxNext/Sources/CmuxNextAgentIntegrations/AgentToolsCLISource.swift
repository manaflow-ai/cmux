import CmuxNextProcessEnvironment
public import CmuxNextSettings
public import Foundation
import os

/// Settings' cmux Tools source over the bundled CLI: the choice is `agents.cmuxMcp`, read from and
/// written through the app's settings owner (the person's own write; no key is the default `on`); the
/// agents are `cmux setup mcp`'s report (the code a person or an agent runs in a terminal), which
/// writes nothing. The CLI runs off the main thread with the login `PATH` a terminal has, so it
/// finds the `claude` and `codex` a terminal finds.
@MainActor
public final class AgentToolsCLISource: AgentToolsSource {
    private let cli: @MainActor () async -> URL?
    private let settings: @MainActor () -> SettingsController?
    private let rememberedPath: @Sendable () -> String?

    /// `settings` is the app's settings owner (nil before it started).
    public init(cli: @escaping @MainActor () async -> URL?, settings: @escaping @MainActor () -> SettingsController?,
                rememberedPath: @escaping @Sendable () -> String? = { nil }) {
        self.cli = cli
        self.settings = settings
        self.rememberedPath = rememberedPath
    }

    /// Read inside observation, so a view of it follows an answer given anywhere.
    public func agentToolsChoice() -> AgentToolsChoice {
        AgentToolsChoice(settingsValue: settings()?.snapshot.root.value(at: AgentToolsChoice.path)?.stringValue)
    }

    public func setAgentToolsChoice(_ choice: AgentToolsChoice) async -> Bool {
        guard let settings = settings() else { return false }
        do {
            try await settings.setSetting(at: AgentToolsChoice.path, to: .string(choice.rawValue), by: .user)
            return true
        } catch {
            Logger(subsystem: "com.cmuxterm.app.next", category: "onboarding")
                .error("agents.cmuxMcp write refused: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    public func agentToolsAgents() async -> [AgentToolsAgent] {
        await agentToolsReport()?.agents ?? []
    }

    public func agentToolsReport() async -> AgentToolsReport? {
        guard let cli = await cli(), let report = await Self.setupMCP(cli, [], rememberedPath: rememberedPath) else { return nil }
        return await Self.parseReport(report)
    }

    /// The setup report's agents and manual lines, parsed off the main actor.
    @concurrent nonisolated static func parseReport(_ report: Data) async -> AgentToolsReport? {
        guard let agents = AgentToolsAgent.agents(setupReport: report) else { return nil }
        return AgentToolsReport(agents: agents, manual: AgentToolsAgent.manualCommands(setupReport: report))
    }

    /// A `--remove` report, parsed off the main actor.
    @concurrent nonisolated static func parseRemoval(_ data: Data) async -> AgentToolsRemoval {
        AgentToolsRemoval(removeReport: data)
    }

    public func removeLeftoverEntry(_ id: String) async -> AgentToolsRemoval {
        guard ["claude", "codex"].contains(id), let cli = await cli(),
              let data = await Self.setupMCP(cli, ["--remove", id, "--confirm"], rememberedPath: rememberedPath) else { return .failed }
        return await Self.parseRemoval(data)
    }

    /// `cmux --json setup mcp <arguments>` off the main thread; its stdout (a failed run prints its
    /// report there too), or nil when it did not run.
    @concurrent nonisolated static func setupMCP(_ cli: URL, _ arguments: [String],
                                                 rememberedPath: @Sendable () -> String? = { nil }) async -> Data? {
        var environment = ProcessInfo.processInfo.environment
        if let path = rememberedPath() { environment["PATH"] = path }
        let result = try? await ChildProcessRunner.run(executable: cli, arguments: ["--json", "setup", "mcp"] + arguments,
                                                  environment: environment, timeout: .seconds(90), clock: ContinuousClock())
        return result?.stdout
    }
}
