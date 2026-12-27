import CmuxNextPages
import Foundation
import Testing

/// The Markdown omnibar and the file explorer ask git about a folder as soon as it is shown. What
/// the repository there names as a program must not run for that.
struct ProcessMarkdownGitRunnerConfinementTests {
    private func git(_ folder: URL, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder.path, "-c", "user.name=t", "-c", "user.email=t@t"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(arguments)")
    }

    @Test func readsRunNoProgramOfTheRepository() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("markdown-git-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("repo", isDirectory: true)
        let ran = base.appendingPathComponent("ran", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ran, withIntermediateDirectories: true)
        let page = folder.appendingPathComponent("a.md")
        try git(folder, "init", "-q")
        try Data("one\n".utf8).write(to: page)
        try Data("* filter=planted diff=planted\n".utf8).write(to: folder.appendingPathComponent(".gitattributes"))
        try git(folder, "add", ".")
        try git(folder, "commit", "-q", "-m", "first")
        try Data("two\n".utf8).write(to: page)
        // Each leaves its name; a filter also has to copy its input.
        for (setting, name) in [("filter.planted.clean", "filter"), ("core.fsmonitor", "fsmonitor"), ("diff.external", "external"),
                                ("diff.planted.command", "command"), ("diff.planted.textconv", "textconv")] {
            try git(folder, "config", setting, "touch '\(ran.path)/\(name)'; cat </dev/stdin #")
        }
        let runner = ProcessMarkdownGitRunner(timeout: .seconds(30))
        let status = await runner.run(["status", "--porcelain=v2", "--branch", "--", "a.md"], in: folder.path)
        let diff = await runner.run(["diff", "HEAD", "--", "a.md"], in: folder.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ran.path) == [], "programs the repository names ran")
        #expect(status?.status == 0 && status?.output.contains("a.md") == true)
        #expect(diff?.output.contains("+two") == true)
    }
}
