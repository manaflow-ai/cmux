import CmuxNextWakeups
import Foundation
import Testing

/// Throwaway: the same git run with both streams in one pipe, as before the fix.
@Suite nonisolated struct AgentPaneGitMergedProbeTests {
    @Test func onepipe() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: "git-merged-\(UUID().uuidString)").path
        let script = "mkdir '\(repo)' && cd '\(repo)' && git init -q && printf 'one\\n' > a.txt && git add a.txt && git -c user.name=t -c user.email=t@t commit -qm one && git config core.autocrlf input && git config core.safecrlf warn && printf 'two\\r\\n' > a.txt && git diff --name-only HEAD --"
        let merged = try await AsyncProcess().run(ProcessRequest(URL(fileURLWithPath: "/bin/sh"), ["-c", script], errorOutput: .merge, timeout: .seconds(30)))
        print("PROBE merged list: \(merged.text.split(separator: "\n").map(String.init))")
        #expect(merged.text == "a.txt\n", "RED AS EXPECTED: \(merged.text)")
    }
}
