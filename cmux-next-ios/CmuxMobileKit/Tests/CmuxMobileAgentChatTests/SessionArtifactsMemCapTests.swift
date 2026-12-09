import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// MEM-CAP: a chat that named a whole tree (a listing in a prompt or tool output) listed every
/// path in its Artifacts browser. The browser's list holds at most `TerminalArtifact.heldLimit`,
/// the most relevant, with room kept for links; the composer's `@` candidates still search the
/// whole chat.
@Suite struct SessionArtifactsMemCapTests {
    static func turns(paths: Int, links: Int = 0) -> [AgentTurn] {
        var turns: [AgentTurn] = []
        for index in 0..<(paths / 500) {
            let prompt = (0..<500).map { "see src/dir\(index)/file\(index * 500 + $0).swift" }.joined(separator: "\n")
            turns.append(AgentTurn(id: "t\(index)", prompt: prompt, promptAt: Date(timeIntervalSince1970: Double(index))))
        }
        if links > 0 {
            let prompt = (0..<links).map { "read https://docs.example.com/page\($0)" }.joined(separator: "\n")
            turns.insert(AgentTurn(id: "links", prompt: prompt, promptAt: Date(timeIntervalSince1970: 0)), at: 0)
        }
        return turns
    }

    @Test func tenThousandReferencesHoldAtMostTheCap() {
        let collected = SessionArtifacts.collect(turns: Self.turns(paths: 10_000), subagents: [], cwd: "/repo",
                                                 limit: TerminalArtifact.heldLimit)
        print("SESSION-ARTIFACTS-MEMCAP references 10000, held \(collected.artifacts.count), cap \(TerminalArtifact.heldLimit)")
        #expect(collected.artifacts.count <= TerminalArtifact.heldLimit)
        #expect(collected.artifacts.count > 0)
        // The browser lists the highest order first; orders stay dense under the cap.
        #expect(Set(collected.artifacts.map(\.order)) == Set(0..<collected.artifacts.count))
    }

    /// Links rank last: a long listing must not push every link out of the browser.
    @Test func linksKeepTheirRoomPastTheCap() {
        let collected = SessionArtifacts.collect(turns: Self.turns(paths: 2_000, links: 3), subagents: [], cwd: "/repo",
                                                 limit: TerminalArtifact.heldLimit)
        #expect(collected.artifacts.count == TerminalArtifact.heldLimit)
        #expect(collected.artifacts.filter { $0.kind == .link }.count == 3)
    }

    /// The `@` picker (no limit) still finds a file named early in a long chat.
    @Test func mentionCandidatesAreNotCapped() {
        let all = SessionArtifacts.collect(turns: Self.turns(paths: 2_000), subagents: [], cwd: "/repo")
        #expect(all.artifacts.count == 2_000)
        #expect(all.artifacts.contains { $0.reference == "src/dir0/file0.swift" })
    }
}
