import Foundation
import Testing
@testable import CmuxNextDaemon

/// The user's Ghostty `command` and `env` reach a terminal the daemon spawns (cmux-daemon-launch-core
/// `ghostty_launch`): the provider reads them from the config files the app applied.
@Suite("Ghostty launch keys")
struct GhosttyLaunchTests {
    private func configFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "cmux-ghostty-launch-\(UUID().uuidString).config")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// `env` reaches the terminal (cmux's own keys still win) and `command` becomes the launch argv.
    @Test
    func theProviderAppliesTheUsersGhosttyCommandAndEnv() async throws {
        let file = try configFile("command = direct:/bin/echo hi\nenv = FOO=bar\nenv = CMUX_SURFACE_ID=mine\n")
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = TerminalEnvironment.instance.shared(
            base: [:], overrides: ["CMUX_SURFACE_ID": "cmux"], login: { ["SHELL": "/bin/zsh", "PATH": "/usr/bin"] },
            ghosttyConfigFiles: { [file.path] })
        let env = await provider()
        #expect(env["FOO"] == "bar")
        #expect(env["CMUX_SURFACE_ID"] == "cmux")
        #expect(env["CMUX_TUI_ARGV"] == #"["/bin/echo","hi"]"#)
    }

    /// No config file sets `command`: the daemon picks the shell as before.
    @Test
    func noCommandLeavesTheShellToTheDaemon() async {
        let providers = [
            TerminalEnvironment.instance.shared(base: [:], login: { ["SHELL": "/bin/zsh"] }),
            TerminalEnvironment.instance.shared(base: [:], login: { ["SHELL": "/bin/zsh"] }, ghosttyConfigFiles: { [] }),
        ]
        for provider in providers {
            #expect(await provider()["CMUX_TUI_ARGV"] == nil)
        }
    }
}
