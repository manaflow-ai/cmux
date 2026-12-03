import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// MEM-CAP: a chat that named a whole tree (a listing in a prompt or tool output) listed every
/// path in its Artifacts browser. It holds at most `TerminalArtifact.heldLimit`, the most
/// relevant.
@Suite struct SessionArtifactsMemCapTests {
    @Test func tenThousandReferencesHoldAtMostTheCap() {
        var turns: [AgentTurn] = []
        for index in 0..<20 {
            let prompt = (0..<500).map { "see src/dir\(index)/file\(index * 500 + $0).swift" }.joined(separator: "\n")
            turns.append(AgentTurn(id: "t\(index)", prompt: prompt, promptAt: Date(timeIntervalSince1970: Double(index))))
        }
        let collected = SessionArtifacts.collect(turns: turns, subagents: [], cwd: "/repo")
        print("SESSION-ARTIFACTS-MEMCAP references 10000, held \(collected.artifacts.count), cap \(TerminalArtifact.heldLimit)")
        #expect(collected.artifacts.count <= TerminalArtifact.heldLimit)
        #expect(collected.artifacts.count > 0)
        // The browser lists the highest order first; orders stay dense under the cap.
        #expect(Set(collected.artifacts.map(\.order)) == Set(0..<collected.artifacts.count))
    }
}
