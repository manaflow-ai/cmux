@testable import CmuxNextAgentPane
import Foundation
import Testing

/// Git and `gh` write warnings to standard error and still succeed. Their answer (paths, a hash, a patch, JSON) is
/// standard output alone: with both in one text a warning became a path of the list, or made the JSON unreadable.
@Suite(.timeLimit(.minutes(1))) nonisolated struct AgentPaneGitWarningTests {
    private static func sh(_ script: String) async -> AgentPaneGitProcess.Outcome {
        await AgentPaneGitProcess.output(["-c", script], executable: "/bin/sh", timeout: .seconds(30))
    }

    /// Real git: a file with CRLF line ends in a repository that converts them warns on every diff.
    @Test func aWarningOfGitIsNotAPathOfItsList() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: "git-warning-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: repo) }
        func git(_ arguments: String...) async -> AgentPaneGitProcess.Outcome {
            await AgentPaneGitProcess.output(["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t"] + arguments, timeout: .seconds(20))
        }
        #expect(await git("init", "-q").status == 0)
        try "one\n".write(toFile: repo + "/a.txt", atomically: true, encoding: .utf8)
        #expect(await git("add", "a.txt").status == 0)
        #expect(await git("commit", "-q", "-m", "one").status == 0)
        #expect(await git("config", "core.autocrlf", "input").status == 0)
        #expect(await git("config", "core.safecrlf", "warn").status == 0)
        try "two\r\n".write(toFile: repo + "/a.txt", atomically: true, encoding: .utf8)

        let names = await git("diff", "--name-only", "HEAD", "--")
        #expect(names.status == 0)
        #expect(names.errors.contains("warning:"), "SETUP: git printed no warning: \(names)")
        #expect(!names.text.contains("warning:"), "\(names.text)")
    }

    @Test func aWarningBeforeJSONLeavesTheJSONReadable() async {
        let answer = await Self.sh(#"echo 'warning: a newer gh is available' >&2; echo '{"state":"OPEN","url":"https://github.com/o/r/pull/7","number":7}'"#)
        #expect(answer.status == 0)
        #expect(AgentPaneGitPullRequest.opened(fromView: answer.text) != nil, "\(answer)")
    }

    /// Both pipes fill far past their buffers at once: neither waits for the other to be read.
    @Test func bothPipesAreReadAtOnce() async {
        let answer = await Self.sh("i=0; while [ $i -lt 4000 ]; do printf '%0100d\\n' $i; printf '%0100d\\n' $i >&2; i=$((i+1)); done")
        #expect(answer.status == 0)
        #expect(answer.text.utf8.count == 4000 * 101)
        #expect(answer.errors.utf8.count == 4000 * 101)
    }

    /// A failure still says why, whichever pipe holds the reason.
    @Test func aFailureNamesItsReasonFromEitherPipe() async {
        #expect(await Self.sh("echo 'hint: x' >&2; echo 'fatal: no such branch' >&2; exit 128").message == "fatal: no such branch")
        #expect(await Self.sh("echo 'warning: w' >&2; echo 'nothing to commit, working tree clean'; exit 1").message == "nothing to commit, working tree clean")
        let signedOut = await Self.sh("echo 'To get started with GitHub CLI, please run:  gh auth login' >&2; exit 4")
        #expect(AgentPaneGitPullRequest.message(signedOut) == AgentPaneGitPullRequest.gitHubSignedOutMessage)
    }
}
