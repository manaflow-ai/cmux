@testable import CmuxNextAccounts
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// Settings' typed sign-in lines: a terminal's input line holds 1024 bytes while the shell starts,
/// so Install and Connect for Antigravity (acpmux's environment twice, 1377 bytes on a NIGHTLY) was
/// cut and ran nothing. A long line runs from a script; a short one is typed as is.
@MainActor struct SettingsHarnessesTypedLineTests {
    @MainActor final class Terminal {
        var lines: [String] = []
    }

    private func make(environment: [String: String]) -> (SettingsHarnesses, Terminal) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-typed-line-\(UUID().uuidString)")
        let acpmux = AcpmuxEnvironment(executable: URL(fileURLWithPath: "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/acpmux"),
            home: directory, socketPath: directory.appending(path: "a.sock").path, daemonArguments: [],
            childEnvironment: environment)
        let terminal = Terminal()
        let harnesses = SettingsHarnesses(environment: { acpmux },
            fetch: { _ in [] },
            fetchHealth: { _, _ in Data(#"{"harnesses":[]}"#.utf8) },
            openTerminal: { line in
                terminal.lines.append(line)
                return true
            })
        return (harnesses, terminal)
    }

    /// A NIGHTLY's acpmux environment: the paths every typed line carries.
    private static let nightly: [String: String] = {
        let home = "/Users/leo", bundle = "com.cmuxterm.app.nightly"
        let support = "\(home)/Library/Application Support/cmux-next/builds/\(bundle)/config"
        return ["ACPMUX_HOME": "\(home)/.acpmux/builds/\(bundle)", "ACPMUX_HOST_BUDGET": "\(support)/host-budget.json",
                "ACPMUX_SECRET_TOOLS": "1", "ACPMUX_SOCKET": "/tmp/acpmux-501/58ee41249a35e992.sock",
                "CMUX_AGENT_SKILLS_DIR": "\(support)/skills", "CMUX_AUTOMATIONS_DIR": "\(support)/automations",
                "CMUX_BUNDLED_CLI_PATH": "/Applications/cmux NIGHTLY.app/Contents/Resources/bin"]
    }()

    @Test func antigravityInstallAndSignInRunsFromAScriptUnderTheTerminalsLineLimit() async throws {
        let (harnesses, terminal) = make(environment: Self.nightly)
        _ = try await harnesses.run(.object(["action": "signIn", "id": "antigravity"]), context: nil)
        let typed = try #require(terminal.lines.first)
        #expect(typed.utf8.count < 1024)
        #expect(typed.hasPrefix("/bin/sh '"))
        let path = String(typed.dropFirst("/bin/sh '".count).dropLast())
        defer { try? FileManager.default.removeItem(atPath: path) }
        let script = try String(contentsOfFile: path, encoding: .utf8)
        #expect(script.hasPrefix("#!/bin/sh\nrm -f \"$0\"\n"))
        #expect(script.contains("'harness' 'install' 'antigravity' && "))
        #expect(script.contains("'harness' 'login' '--' 'antigravity'"))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }

    @Test func aShortLineIsTypedAsIs() async throws {
        let (harnesses, terminal) = make(environment: [:])
        try await harnesses.typeLine("gh auth login --web")
        #expect(terminal.lines == ["gh auth login --web"])
    }

    @Test func theScriptRunsTheLineAndRemovesItself() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cn-typed-run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "ran")
        let line = "X='\(String(repeating: "a", count: 1200))' /usr/bin/touch '\(marker.path)'"
        let typed = try await SettingsHarnesses.scriptLine(for: line, folder: folder)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", typed]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("cmux-sign-in-") }
        #expect(left.isEmpty)
    }
}
