import CmuxNextBrowser
import Foundation
import Testing

/// Aziz, 2026-12-21: a commit hash Claude Code prints (`6b3e2bb`) could not be Cmd-clicked. A
/// Cmd-click on a hash goes through ``TerminalLinkResolver`` (the click's and the link filter's
/// resolver) to the commit's page on the repository's forge. The repository here is a real one
/// made by `git`: a loose commit, the same commit packed by `git gc`, a linked worktree.
@Suite(.serialized) struct TerminalCommitLinkTests {
    struct Repo {
        let root: URL
        let head: String

        init(remote: String? = "git@github.com:manaflow-ai/cmux.git") throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("commit-link-\(UUID().uuidString)")
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try "hi\n".write(to: root.appendingPathComponent("sub/a.txt"), atomically: true, encoding: .utf8)
            try Self.git(["init", "-q"], in: root)
            if let remote { try Self.git(["remote", "add", "origin", remote], in: root) }
            try Self.git(["add", "-A"], in: root)
            try Self.git(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "one"], in: root)
            var head = try Self.git(["rev-parse", "HEAD"], in: root)
            // A hash whose 7-character prefix is all digits reads as a number, not a hash: reword
            // until it has a letter (the dates are fixed, so this is the same every run).
            var round = 0
            while !TerminalCommitLink.isHash(String(head.prefix(7))) {
                round += 1
                try Self.git(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--amend", "-qm", "one \(round)"], in: root)
                head = try Self.git(["rev-parse", "HEAD"], in: root)
            }
            self.head = head
        }

        @discardableResult
        static func git(_ arguments: [String], in folder: URL) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", folder.path] + arguments
            process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "HOME": folder.path,
                                   "GIT_AUTHOR_DATE": "2026-12-21T12:00:00Z", "GIT_COMMITTER_DATE": "2026-12-21T12:00:00Z"]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func aShortHashOpensItsCommitPageFromALooseObject() throws {
        let repo = try Repo()
        defer { repo.remove() }
        let short = String(repo.head.prefix(7))
        let target = TerminalLinkResolver().resolve(short, cwd: repo.root.appendingPathComponent("sub").path)
        #expect(target == .url(URL(string: "https://github.com/manaflow-ai/cmux/commit/\(repo.head)")!))
        // As Claude Code prints it: in backticks, before a comma.
        #expect(TerminalLinkResolver().resolve("`\(short)`,", cwd: repo.root.path) == target)
    }

    @Test func aPackedCommitIsFoundInThePackIndex() throws {
        let repo = try Repo(remote: "https://user:token@gitlab.com/group/project.git")
        defer { repo.remove() }
        try Repo.git(["gc", "-q"], in: repo.root)
        let loose = repo.root.appendingPathComponent(".git/objects/\(repo.head.prefix(2))/\(repo.head.dropFirst(2))")
        #expect(!FileManager.default.fileExists(atPath: loose.path), "gc left the commit loose")
        #expect(TerminalCommitLink().url(for: String(repo.head.prefix(9)), cwd: repo.root.path)?.absoluteString
            == "https://gitlab.com/group/project/-/commit/\(repo.head)")
    }

    @Test func aLinkedWorktreeReadsTheMainRepository() throws {
        let repo = try Repo(remote: "ssh://git@github.com/manaflow-ai/cmux")
        defer { repo.remove() }
        let worktree = repo.root.deletingLastPathComponent().appendingPathComponent(repo.root.lastPathComponent + "-wt")
        defer { try? FileManager.default.removeItem(at: worktree) }
        try Repo.git(["worktree", "add", "-q", "--detach", worktree.path], in: repo.root)
        #expect(TerminalCommitLink().url(for: String(repo.head.prefix(8)), cwd: worktree.path)?.absoluteString
            == "https://github.com/manaflow-ai/cmux/commit/\(repo.head)")
    }

    @Test func aHashThatNamesNothingOrNoWebRemoteIsNoLink() throws {
        let repo = try Repo()
        defer { repo.remove() }
        let missing = repo.head.hasPrefix("abcdef1") ? "abcdef2" : "abcdef1"
        #expect(TerminalLinkResolver().resolve(missing, cwd: repo.root.path) == nil)
        // A number, an uppercase word, too short.
        #expect(TerminalLinkResolver().resolve("2026122", cwd: repo.root.path) == nil)
        #expect(!TerminalCommitLink.isHash(repo.head.prefix(7).uppercased()))
        #expect(!TerminalCommitLink.isHash(String(repo.head.prefix(6))))

        let local = try Repo(remote: nil)
        defer { local.remove() }
        #expect(TerminalLinkResolver().resolve(String(local.head.prefix(7)), cwd: local.root.path) == nil)
        // Outside any repository.
        #expect(TerminalCommitLink().url(for: String(repo.head.prefix(7)), cwd: "/") == nil)
    }

    @Test func remoteFormsMapToTheirForgePages() {
        let cases: [(String, String?)] = [
            ("git@github.com:o/r.git", "https://github.com/o/r"),
            ("https://github.com/o/r", "https://github.com/o/r"),
            ("https://x-access-token:secret@github.com/o/r.git/", "https://github.com/o/r"),
            ("ssh://git@bitbucket.org:22/o/r.git", "https://bitbucket.org/o/r"),
            // A web remote keeps its scheme and port; an SSH port is the transport's.
            ("https://git.example.com:8443/team/repo.git", "https://git.example.com:8443/team/repo"),
            ("http://git.lan:3000/team/repo", "http://git.lan:3000/team/repo"),
            ("https://git.example.com:/team/repo", nil),
            ("/Users/me/repos/r.git", nil),
            ("file:///Users/me/r.git", nil),
            ("github.com:r", nil),
        ]
        for (remote, base) in cases {
            #expect(TerminalCommitLink.webBase(remote: remote)?.absoluteString == base, "\(remote)")
        }
        #expect(TerminalCommitLink.commitPath(host: "bitbucket.org") == "/commits/")
    }

    /// `git` reads a quoted value and drops a comment after it: so does the link.
    @Test func aQuotedRemoteWithACommentStillLinks() throws {
        let repo = try Repo(remote: nil)
        defer { repo.remove() }
        let config = repo.root.appendingPathComponent(".git/config")
        let text = try String(contentsOf: config, encoding: .utf8)
            + "[remote \"origin\"]\n\turl = \"https://github.com/o/r#1.git\" # the fork\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        #expect(try Repo.git(["config", "remote.origin.url"], in: repo.root) == "https://github.com/o/r#1.git")
        let url = TerminalCommitLink().url(for: String(repo.head.prefix(7)), cwd: repo.root.path)
        // `#` is no repository name character: the quoted value is read whole, then refused.
        #expect(url == nil)
        let plain = try String(contentsOf: config, encoding: .utf8)
            .replacingOccurrences(of: "\"https://github.com/o/r#1.git\" # the fork", with: "\"https://github.com/o/r.git\" ; the fork")
        try plain.write(to: config, atomically: true, encoding: .utf8)
        #expect(TerminalCommitLink().url(for: String(repo.head.prefix(7)), cwd: repo.root.path)?.absoluteString
            == "https://github.com/o/r/commit/\(repo.head)")
    }

    /// A damaged pack index (a bucket ending past the index's last name) is skipped, never read
    /// past its end: the loose commit still links.
    @Test func aDamagedPackIndexIsSkipped() throws {
        let repo = try Repo()
        defer { repo.remove() }
        var index = Data([0xFF, 0x74, 0x4F, 0x63, 0, 0, 0, 2])
        let first = Int(UInt8(repo.head.prefix(2), radix: 16) ?? 0)
        for bucket in 0..<256 {
            let end: UInt32 = bucket >= first && bucket < 255 ? 2 : 0
            index.append(contentsOf: [UInt8(end >> 24), UInt8(end >> 16 & 0xFF), UInt8(end >> 8 & 0xFF), UInt8(end & 0xFF)])
        }
        let pack = repo.root.appendingPathComponent(".git/objects/pack")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        try index.write(to: pack.appendingPathComponent("pack-damaged.idx"))
        #expect(TerminalCommitLink().url(for: String(repo.head.prefix(7)), cwd: repo.root.path)?.absoluteString
            == "https://github.com/manaflow-ai/cmux/commit/\(repo.head)")
    }
}
