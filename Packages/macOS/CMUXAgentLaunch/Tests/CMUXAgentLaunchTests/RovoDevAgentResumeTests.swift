import CMUXAgentLaunch
import Testing

/// Rovo Dev CLI runs as `acli rovodev run`. Rovo CLI, which replaces it, is a
/// standalone `rovo` executable that runs as `rovo run`, so a captured `rovo`
/// launch must not gain the `rovodev` subcommand.
@Suite("Rovo agent resume")
struct RovoDevAgentResumeTests {
    @Test("Resumes a Rovo CLI launch with rovo run --restore")
    func resumesRovoCLILaunch() {
        #expect(
            AgentResumeArgv().builtInKind(
                kind: "rovodev",
                sessionId: "SID",
                executablePath: "/Users/example/.local/bin/rovo",
                arguments: [
                    "/Users/example/.local/bin/rovo",
                    "run",
                    "--restore", "old-session",
                    "--config-file", "/tmp/rovo config.yml",
                ]
            ) == [
                "/Users/example/.local/bin/rovo",
                "run",
                "--restore", "SID",
                "--config-file", "/tmp/rovo config.yml",
            ]
        )
        #expect(
            AgentResumeArgv().builtInKind(
                kind: "rovodev",
                sessionId: "SID",
                executablePath: nil,
                arguments: ["rovo"]
            ) == ["rovo", "run", "--restore", "SID"]
        )
    }

    @Test("Keeps acli rovodev run --restore for Rovo Dev CLI")
    func resumesRovoDevCLILaunch() {
        #expect(
            AgentResumeArgv().builtInKind(
                kind: "rovodev",
                sessionId: "SID",
                executablePath: "/opt/homebrew/bin/acli",
                arguments: ["/opt/homebrew/bin/acli", "rovodev", "run", "--restore", "old-session"]
            ) == ["/opt/homebrew/bin/acli", "rovodev", "run", "--restore", "SID"]
        )
    }

    @Test("Relaunches a Rovo CLI launch with rovo run")
    func relaunchesRovoCLILaunch() {
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                [
                    "/Users/example/.local/bin/rovo",
                    "run",
                    "--restore", "old-session",
                    "--config-file", "/tmp/rovo config.yml",
                ],
                launcher: "rovodev",
                fallbackKind: "rovodev"
            ) == [
                "/Users/example/.local/bin/rovo",
                "run",
                "--config-file", "/tmp/rovo config.yml",
            ]
        )
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["acli", "rovodev", "run", "--restore", "old-session"],
                launcher: "rovodev",
                fallbackKind: "rovodev"
            ) == ["acli", "rovodev", "run"]
        )
    }

    @Test("Does not restore Rovo CLI's non-interactive commands")
    func rejectsRovoCLIServerCommands() {
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["rovo", "serve", "8123"],
                launcher: "rovodev",
                fallbackKind: "rovodev"
            ) == nil
        )
        #expect(
            AgentResumeArgv().builtInKind(
                kind: "rovodev",
                sessionId: "SID",
                executablePath: nil,
                arguments: ["rovo", "serve", "8123"]
            ) == nil
        )
    }
}
