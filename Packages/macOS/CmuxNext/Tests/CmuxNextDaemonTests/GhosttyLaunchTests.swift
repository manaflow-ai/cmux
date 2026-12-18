import Foundation
import Testing
@testable import CmuxNextDaemon

/// Ghostty's `command`, `initial-command`, `env`, `input` and `wait-after-command` reach a terminal the
/// daemon spawns (GhosttyLaunch, cmux-daemon-launch-core `ghostty_launch`).
@Suite("Ghostty launch keys")
struct GhosttyLaunchTests {
    private func configFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "cmux-ghostty-launch-\(UUID().uuidString).config")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// The provider reads the config files the app applied: `env` reaches the terminal (cmux's own keys
    /// still win), `command` becomes the launch argv, and `input` rides to `DaemonConnection` in base64.
    @Test
    func theProviderAppliesTheUsersGhosttyLaunchKeys() async throws {
        let file = try configFile("""
            command = direct:/bin/echo hi
            env = FOO=bar
            env = CMUX_SURFACE_ID=mine
            input = raw:ls\\n
            """)
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = TerminalEnvironment.instance.shared(
            base: [:], overrides: ["CMUX_SURFACE_ID": "cmux"], login: { ["SHELL": "/bin/zsh", "PATH": "/usr/bin"] },
            ghosttyConfigFiles: { [file.path] })
        let env = await provider()
        #expect(env["FOO"] == "bar")
        #expect(env["CMUX_SURFACE_ID"] == "cmux")
        let argv = try #require(env[GhosttyLaunch.argvKey]?.data(using: .utf8))
        #expect(try JSONDecoder().decode([String].self, from: argv) == ["/bin/echo", "hi"])
        #expect(env[GhosttyLaunch.inputKey] == Data("ls\n".utf8).base64EncodedString())
    }

    /// `initial-command` runs in the first terminal of a launch only.
    @Test
    func initialCommandIsTheFirstTerminalsOnly() async throws {
        let file = try configFile("command = direct:/bin/zsh\ninitial-command = direct:/usr/bin/top\n")
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = TerminalEnvironment.instance.shared(base: [:], login: { ["SHELL": "/bin/zsh"] },
                                                           ghosttyConfigFiles: { [file.path] })
        #expect(await provider()[GhosttyLaunch.argvKey] == #"["/usr/bin/top"]"#)
        #expect(await provider()[GhosttyLaunch.argvKey] == #"["/bin/zsh"]"#)
    }

    /// No config file sets them: the daemon picks the shell as before.
    @Test
    func noLaunchKeysLeaveTheShellToTheDaemon() async {
        let providers = [
            TerminalEnvironment.instance.shared(base: [:], login: { ["SHELL": "/bin/zsh"] }),
            TerminalEnvironment.instance.shared(base: [:], login: { ["SHELL": "/bin/zsh"] }, ghosttyConfigFiles: { [] }),
        ]
        for provider in providers {
            let env = await provider()
            #expect(env[GhosttyLaunch.argvKey] == nil)
            #expect(env[GhosttyLaunch.inputKey] == nil)
        }
    }

    /// The input key never goes to the daemon: a creation sends it once by the new terminal's id.
    @Test
    func aCreationCarriesItsInputOutOfTheEnv() throws {
        let terminal = TerminalID.generate()
        var options = SpawnOptions(env: ["A": "1", GhosttyLaunch.inputKey: Data("hi\n".utf8).base64EncodedString()])
        options.terminalID = terminal
        let taken = options.takingStartupInput()
        #expect(taken.options.env == ["A": "1"])
        #expect(taken.input == StartupInput(terminalID: terminal.rawValue, bytes: Data("hi\n".utf8)))
        // Without a terminal id there is nowhere to send it; the key is still removed.
        let anonymous = SpawnOptions(env: [GhosttyLaunch.inputKey: "aGkK"]).takingStartupInput()
        #expect(anonymous.input == nil && anonymous.options.env == [:])
    }

    @Test
    func theFirstTerminalIsTakenOnce() {
        let first = GhosttyLaunch.FirstTerminal()
        #expect(first.take())
        #expect(!first.take())
    }
}
