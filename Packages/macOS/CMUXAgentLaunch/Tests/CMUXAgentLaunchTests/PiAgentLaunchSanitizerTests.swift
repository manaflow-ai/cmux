import CMUXAgentLaunch
import Testing

@Suite("Pi agent launch sanitizer")
struct PiAgentLaunchSanitizerTests {
    @Test(
        "Keeps a Pi value flag's value and the flags after it",
        arguments: [
            ["--agent-dir", "/Users/me/.pi/work", "-t", "read"],
            ["-xt", "bash", "-e", "./ext.ts"],
            ["--exclude-tools", "bash", "-t", "read"],
            ["--use-theme", "dark", "--skill", "review"],
            ["--tui-mode", "regular", "-e", "./ext.ts"],
        ]
    )
    func keepsValueAndFollowingFlags(args: [String]) {
        #expect(AgentLaunchSanitizer.preservedArguments(kind: "pi", args: args) == args)
    }

    @Test("Keeps a trailing Pi value flag whole and drops the prompt after it")
    func keepsTrailingValueFlagWithoutPrompt() {
        #expect(
            AgentLaunchSanitizer.preservedArguments(
                kind: "pi",
                args: ["-t", "read", "-xt", "bash", "fix the failing test"]
            ) == ["-t", "read", "-xt", "bash"]
        )
        #expect(
            AgentLaunchSanitizer.preservedArguments(
                kind: "pi",
                args: ["--agent-dir", "/Users/me/.pi/work", "fix the failing test"]
            ) == ["--agent-dir", "/Users/me/.pi/work"]
        )
    }

    @Test(
        "Drops the Pi session name with its value, since Pi keeps the name in the session",
        arguments: [
            ["-n", "worker", "-t", "read,grep"],
            ["--name", "worker", "-t", "read,grep"],
            ["--name=worker", "-t", "read,grep"],
            ["-t", "read,grep", "-n", "worker"],
        ]
    )
    func dropsSessionName(args: [String]) {
        #expect(AgentLaunchSanitizer.preservedArguments(kind: "pi", args: args) == ["-t", "read,grep"])
    }

    @Test("Drops Pi --session-id with its value, since the restore passes --session")
    func dropsSessionIDSelector() {
        #expect(
            AgentLaunchSanitizer.preservedArguments(
                kind: "pi",
                args: ["--session-id", "0199c0de", "-t", "read"]
            ) == ["-t", "read"]
        )
        #expect(
            AgentLaunchSanitizer.preservedArguments(
                kind: "pi",
                args: ["--session-id=0199c0de", "-t", "read"]
            ) == ["-t", "read"]
        )
        #expect(
            AgentLaunchSanitizer.sanitizedLaunchArguments(
                ["pi", "-n", "worker", "--session-id", "0199c0de", "-xt", "bash", "start here"],
                launcher: "pi",
                fallbackKind: "pi"
            ) == ["pi", "-xt", "bash"]
        )
    }

    @Test("Campfire keeps the Pi value flags it forwards and still drops its own --name")
    func campfireInheritsPiValueFlags() {
        #expect(
            AgentLaunchSanitizer.preservedArguments(
                kind: "campfire",
                args: ["-xt", "bash", "--name", "alice", "--relay", "wss://relay.example/ws"]
            ) == ["-xt", "bash", "--relay", "wss://relay.example/ws"]
        )
    }
}
