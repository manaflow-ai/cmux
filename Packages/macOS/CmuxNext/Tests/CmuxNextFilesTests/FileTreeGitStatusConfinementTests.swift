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

    /// A repository whose `a.txt` goes through the filter `driver`, a program that leaves its mark.
    private func filtered(_ temp: TempFolder, by driver: String) throws -> URL {
        let folder = try repository(temp, "repo", attributes: "a.txt filter=\(driver)\n")
        // Written as bytes: a git run here would rewrite an accented name.
        let config = try FileHandle(forWritingTo: folder.appendingPathComponent(".git/config"))
        try config.seekToEnd()
        try config.write(contentsOf: Data("[filter \"\(driver)\"]\n\tclean = \"\(try program(temp, "clean"))\"\n\trequired = true\n".utf8))
        try config.close()
        return folder
    }

    /// `a=b`: a `-c` setting would end the name at its `=`.
    @Test(arguments: ["planted", "a=b"]) func badgesRunNoFilterOfTheRepository(driver: String) async throws {
        let temp = try TempFolder()
        let badges = await FileTreeLocalSupport.gitStatus(in: try filtered(temp, by: driver))
        #expect(ran(temp).isEmpty, "a program the repository names ran")
        #expect(badges["a.txt"] == "M")
    }

    /// `é` in one scalar and in two, and a mark that joins the dot before it: a name that cannot be
    /// handed over as it is gives no badges, and runs nothing.
    @Test(arguments: ["caf\u{E9}", "cafe\u{301}", "\u{301}x"]) func aFilterNameThatCannotBeTurnedOffGivesNoBadges(driver: String) async throws {
        let temp = try TempFolder()
        let badges = await FileTreeLocalSupport.gitStatus(in: try filtered(temp, by: driver))
        #expect(ran(temp).isEmpty, "a program the repository names ran")
        #expect(badges.isEmpty)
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

    /// A commit can hold plain files that git takes for a repository, with settings of their own.
    @Test func filesOfARepositoryAreNotARepository() async throws {
        let temp = try TempFolder()
        let folder = try repository(temp, "repo")
        let sub = try temp.folder("repo/sub")
        for name in ["objects", "refs"] {
            try Data().write(to: try temp.folder("repo/sub/\(name)").appendingPathComponent("k"))
        }
        try Data("ref: refs/heads/main\n".utf8).write(to: sub.appendingPathComponent("HEAD"))
        try Data("[core]\n\tbare = false\n\tworktree = .\n".utf8).write(to: sub.appendingPathComponent("config"))
        #expect(await FileTreeLocalSupport.gitStatus(in: sub).isEmpty, "git read the files as a repository")
        #expect(await FileTreeLocalSupport.gitStatus(in: folder)["a.txt"] == "M")
    }
}
