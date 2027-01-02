@testable import CmuxNextSidebar
import Testing

@Suite struct SidebarArchivedOrderTests {
    private typealias Row = (index: Int, depth: Int)

    private func workspace(_ index: Int, archived: Bool) -> SidebarWorkspace {
        var row = SidebarWorkspace(id: WorkspaceID("w\(index)"), title: "Workspace \(index)")
        row.isArchived = archived
        return row
    }

    private func baseline(_ drawn: [Row], workspace: (Int) -> SidebarWorkspace?) -> [Row] {
        var kept: [Row] = [], sunk: [Row] = []
        var sinking = false, afterFold = false
        for entry in drawn {
            if entry.index < 0 || entry.depth == 0 || afterFold {
                sinking = entry.index >= 0 && workspace(entry.index)?.isArchived == true
            }
            afterFold = entry.index < 0
            if sinking { sunk.append(entry) } else { kept.append(entry) }
        }
        return sunk.isEmpty ? drawn : kept + sunk
    }

    @Test func archiveRunsPreserveFoldBoundariesAndLookupOrder() {
        let drawn: [Row] = [(0, 0), (1, 1), (-1, 2), (2, 1), (3, 1), (4, 0), (5, 1), (6, 0)]
        let rows = Dictionary(uniqueKeysWithValues: (0..<6).map { ($0, workspace($0, archived: [0, 3, 4].contains($0))) })
        var reads: [Int] = []
        let result = SidebarLayout.sinkingArchived(drawn) { index in
            reads.append(index)
            return rows[index]
        }
        #expect(result.map(\.index) == [-1, 2, 3, 6, 0, 1, 4, 5])
        #expect(result.map(\.depth) == [2, 1, 1, 0, 0, 1, 0, 1])
        #expect(reads == [0, 2, 4, 6])
        #expect(SidebarLayout.sinkingArchived([]) { _ in nil }.isEmpty)
        #expect(SidebarLayout.sinkingArchived([(0, 0)]) { _ in nil }.map(\.index) == [0])
        #expect(SidebarLayout.sinkingArchived([(0, 0)]) { workspace($0, archived: true) }.map(\.index) == [0])
    }

    @Test func seededOrdersMatchPreviousPartition() {
        var seed: UInt64 = 765
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(bound))
        }
        for fixture in 0..<1_200 {
            var drawn: [Row] = [], rows: [Int: SidebarWorkspace] = [:]
            for i in 0..<next(64) {
                let index = next(8) == 0 ? -1 - next(4) : i
                drawn.append((index, next(4)))
                if next(6) != 0 { rows[i] = workspace(i, archived: next(4) == 0) }
            }
            var beforeReads: [Int] = [], afterReads: [Int] = []
            let before = baseline(drawn) { beforeReads.append($0); return rows[$0] }
            let after = SidebarLayout.sinkingArchived(drawn) { afterReads.append($0); return rows[$0] }
            #expect(before.map(\.index) == after.map(\.index), "fixture \(fixture)")
            #expect(before.map(\.depth) == after.map(\.depth), "fixture \(fixture)")
            #expect(beforeReads == afterReads, "fixture \(fixture)")
        }
    }
}
