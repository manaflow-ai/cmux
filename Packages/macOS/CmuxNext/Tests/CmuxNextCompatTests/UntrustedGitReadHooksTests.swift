import CmuxNextCompat
import Foundation
import Testing

/// Newer git (2.54) starts `hook.<name>.command` for `hook.<name>.event`, and `core.hooksPath` does
/// not turn that off. `git diff` writes the index of a file whose time alone changed, which is such
/// an event.
struct UntrustedGitReadHooksTests {
    private func git(_ arguments: [String], environment: [String: String]? = nil) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test func aReadTurnsOffEachHookThatSettingsName() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("git-hooks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("a.txt"), ran = base.appendingPathComponent("ran")
        try Data("one\n".utf8).write(to: file)
        let at = ["-C", folder.path, "-c", "user.name=t", "-c", "user.email=t@t"]
        for command in [["init", "-q"], ["add", "."], ["commit", "-q", "-m", "first"], ["config", "include.path", "more"]] {
            _ = try git(at + command)
        }
        // A name with a `=`, and one that an included file names.
        for (settings, name) in [("config", "a=b"), ("more", "in.cluded")] {
            let settings = folder.appendingPathComponent(".git/\(settings)").path
            _ = try git(["config", "--file", settings, "hook.\(name).event", "post-index-change"])
            _ = try git(["config", "--file", settings, "hook.\(name).command", "touch '\(ran.path)'"])
        }
        func stale(_ seconds: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: file.path)
        }
        try stale(1_000_000_000)
        _ = try git(at + ["diff", "HEAD"])
        if FileManager.default.fileExists(atPath: ran.path) {
            try FileManager.default.removeItem(at: ran)
        } else {
            // An older git proves only the settings below.
            print("NOT PROVED: \(try git(["--version"])) starts no hook that settings name")
        }

        try stale(1_000_000_100)
        let plain = try #require(UntrustedGitRead.environment(ProcessInfo.processInfo.environment))
        let listing = try git(UntrustedGitRead.filterListing(in: folder.path), environment: plain)
        let off = try #require(UntrustedGitRead.environment(plain, blanking: listing))
        for name in ["a=b", "in.cluded"] {
            let enabled = try git(["-C", folder.path, "config", "--get", "hook.\(name).enabled"], environment: off)
            #expect(enabled == "false\n", "\(name)")
        }
        _ = try git(UntrustedGitRead.arguments(["diff", "--name-only", "HEAD"], in: folder.path), environment: off)
        #expect(!FileManager.default.fileExists(atPath: ran.path), "a hook that the settings name ran")
    }
}
