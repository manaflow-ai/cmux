import CmuxNextDaemon
public import Foundation

// Apart from SettingsTerminalAgentsMcp.swift: CmuxNextDaemon and CmuxNextSettings both name a
// `JSONValue`, and this file needs only the process runner and the login PATH.
extension SettingsTerminalAgentsMcp {
    /// The env keys the agents read their config folder from (cmux-tui `mcp_install.rs` `Env`).
    nonisolated static let configKeys: Set<String> = ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "XDG_CONFIG_HOME", "GEMINI_CLI_HOME"]

    /// Runs the bundled CLI off the main actor with the login `PATH` a terminal has, so it finds the
    /// `claude`, `codex`, `opencode`, `gemini`, `cursor-agent` and `qwen` a terminal finds (an
    /// npm-installed one needs `node` from there too): its exit status, stdout and stderr. Bounded
    /// past `mcp verify`'s own limits (a 20 s handshake and an 8 s ping).
    @concurrent public nonisolated static func run(_ executable: URL, _ arguments: [String]) async throws -> (Int32, Data, Data) {
        var environment = ProcessInfo.processInfo.environment
        if let path = LoginEnvironment.shared.rememberedPath() { environment["PATH"] = path }
        // Where a terminal's agents keep their config, when the person's shell moves it.
        environment.merge(LoginEnvironment.shared.remembered(configKeys)) { $1 }
        let result = try await ProcessRunner.run(executable: executable, arguments: arguments, environment: environment,
                                                 timeout: .seconds(90), clock: ContinuousClock())
        return (result.status, result.stdout, result.stderr)
    }
}
