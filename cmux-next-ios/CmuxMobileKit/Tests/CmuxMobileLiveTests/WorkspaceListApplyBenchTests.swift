import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// The phone's side of a Workspaces list load (`WorkspaceListLoad`'s apply phase): the whole list's
/// reply turned into the tree the app reads (`WorkspaceProjection.reset`), at the sizes a busy Mac
/// has. Off unless `CMUX_LIST_APPLY_BENCH=1`; prints `LIST-APPLY` lines with the median of 5 runs.
/// The rows are `WorkspaceMemoryPerRowTests.reply`'s shape (one screen, two panes, four tabs); it runs
/// on macOS too, so `swift test` gives a number off the phone (the phone's CPU is slower).
@MainActor
@Suite(.serialized) struct WorkspaceListApplyBenchTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_LIST_APPLY_BENCH"] == "1",
                   "a bench: CMUX_LIST_APPLY_BENCH=1"))
    func applyingTheWholeList() async throws {
        for count in [1_500, 2_500, 5_000] {
            let reply = try Self.reply(count)
            var runs: [Double] = []
            for _ in 0..<5 {
                let projection = WorkspaceProjection()
                let start = ContinuousClock.now
                let tree = try await projection.reset(snapshot: reply, macID: "m")
                let took = ContinuousClock.now - start
                runs.append(Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15)
                #expect(tree.workspaces.count == count)
            }
            runs.sort()
            print("LIST-APPLY \(count) workspaces, \(reply.count / 1024) KB: median \(Int(runs[2])) ms (min \(Int(runs[0])), max \(Int(runs[4])))")
        }
    }

    static func reply(_ count: Int) throws -> Data {
        let rows: [[String: Any]] = (1...count).map { index in
            let base = index * 10
            func tab(_ offset: Int, agent: Bool) -> [String: Any] {
                var tab: [String: Any] = ["surface": base + offset, "kind": "pty", "title": "codex: fix the flaky reconnect test \(index)",
                                          "cwd": "/Users/someone/Development/project-\(index % 40)/worktrees/task-\(index)"]
                if agent { tab["conversation"] = ["agent_session": ["session": "0199c0de-5eed-7000-8000-\(base + offset)", "harness": "codex"]] }
                return tab
            }
            return ["id": index, "key": "w\(index)", "name": "Workspace \(index): the task at hand", "resource_id": "ws_\(index)",
                    "screens": [["id": base, "active": true, "active_pane": base, "panes": [
                        ["id": base, "active_tab": 0, "tabs": [tab(1, agent: true), tab(2, agent: false)]],
                        ["id": base + 5, "active_tab": 0, "tabs": [tab(6, agent: true), tab(7, agent: false)]],
                    ]]]]
        }
        let data: [String: Any] = ["workspace_revision": 1, "registry_id": "r", "workspaces": rows]
        return try JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
    }
}
