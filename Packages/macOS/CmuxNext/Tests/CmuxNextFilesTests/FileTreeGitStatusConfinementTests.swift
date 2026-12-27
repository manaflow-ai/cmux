import Foundation
import Testing
@testable import CmuxNextFiles

/// The Files page asks git for its badges with nobody's click, in whatever folder it shows. A
/// repository there names programs in its own settings; the badges must come without running one.
struct FileTreeGitStatusConfinementTests {
    @discardableResult
    private func git(_ folder: URL, _ arguments: String...) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder.path, "-c", "user.name=t", "-c", "user.email=t@t"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "git \(arguments)")
        return process.terminationStatus
    }

    /// A repository at `name` with a committed `a.txt`, changed since at the same length, so a
    /// status has to read it.
    private func repository(_ temp: TempFolder, _ name: String, attributes: String = "") throws -> URL {
        let folder = try temp.folder(name)
        try git(folder, "init", "-q")
        try Data("one\n".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data(attributes.utf8).write(to: folder.appendingPathComponent(".gitattributes"))
        try git(folder, "add", ".")
        try git(folder, "commit", "-q", "-m", "first")
        try Data("two\n".utf8).write(to: folder.appendingPathComponent("a.txt"))
        return folder
    }

    /// A program that leaves its name in `ran` and copies its input.
    private func program(_ temp: TempFolder, _ name: String) throws -> String {
        let ran = try temp.folder("ran")
        return "touch '\(ran.path)/\(name)'; cat"
    }

    private func ran(_ temp: TempFolder) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: temp.url.appendingPathComponent("ran").path)) ?? [])
    }

    /// Names a careless listing would lose: with `=` (a `-c` setting ends there), with a combining
    /// mark first, and two that differ only in how `é` is written.
    @Test(arguments: [["planted"], ["a=b"], ["\u{301}x"], ["caf\u{E9}", "cafe\u{301}"]])
    func badgesRunNoFilterOfTheRepository(drivers: [String]) async throws {
        let temp = try TempFolder()
        let names = ["a.txt", "b.txt"]
        let folder = try repository(temp, "repo", attributes: zip(names, drivers).map { "\($0) filter=\($1)\n" }.joined())
        try Data("one\n".utf8).write(to: folder.appendingPathComponent("b.txt"))
        try git(folder, "add", "b.txt")
        try git(folder, "commit", "-q", "-m", "second")
        try Data("two\n".utf8).write(to: folder.appendingPathComponent("b.txt"))
        for (index, driver) in drivers.enumerated() {
            try git(folder, "config", "filter.\(driver).clean", try program(temp, "clean\(index)"))
            try git(folder, "config", "filter.\(driver).required", "true")
        }
        let badges = await FileTreeLocalSupport.gitStatus(in: folder)
        #expect(ran(temp).isEmpty, "a program the repository names ran")
        #expect(badges["a.txt"] == "M" && badges["b.txt"] == "M")
    }

    /// git looks at a submodule's files with a `git status` inside it, under the submodule's settings.
    @Test func badgesRunNoFilterOfASubmodule() async throws {
        let temp = try TempFolder()
        let folder = try repository(temp, "repo")
        let sub = try repository(temp, "repo/sub", attributes: "* filter=nested\n")
        try git(folder, "add", "sub")
        try git(folder, "commit", "-q", "-m", "sub")
        try git(sub, "config", "filter.nested.clean", try program(temp, "nested"))
        let badges = await FileTreeLocalSupport.gitStatus(in: folder)
        #expect(ran(temp).isEmpty, "a program the submodule names ran")
        #expect(badges["a.txt"] == "M")
        try git(sub, "-c", "filter.nested.clean=", "commit", "-q", "-a", "-m", "next")
        #expect(await FileTreeLocalSupport.gitStatus(in: folder)["sub"] == "M", "a new commit there still shows")
    }
}
