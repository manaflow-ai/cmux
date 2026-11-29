import Foundation
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Testing

/// Personal order is a hot path of every sidebar projection. It must retain daemon order for
/// unranked workspaces while walking the store's already-sorted personal projection once.
@MainActor @Suite(.serialized) struct PersonalSidebarOrderCostTests {
    private static func workspace(_ key: String, id: UInt64) -> WorkspaceModel {
        WorkspaceModel(WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: WorkspaceKey(rawValue: key), name: key))
    }

    @Test func rankedRowsPrecedeUnrankedRowsAndTiesKeepDaemonOrder() throws {
        let models = ["k3", "k-unranked", "k1", "k2", "k4"].enumerated().map {
            Self.workspace($1, id: UInt64($0 + 1))
        }
        let rows = [
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: "k1"), index: 1),
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: "k4"), index: 1),
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: "k2"), index: 0),
            PersonalWorkspace(sessionID: "remote", workspaceKey: WorkspaceKey(rawValue: "k3"), index: 0),
        ]
        let personal = PersonalStore()
        personal.workspaces = rows
        let ordered = PersonalSidebar.order(models, ranks: personal.workspaceRanks(session: "local"))
        #expect(ordered.map(\.id) == ["k2", "k1", "k4", "k3", "k-unranked"])
    }

    /// A same-harness timing row for the PR's Performance table. The test deliberately repeats the
    /// 1,000-workspace projection so the before/after comparison uses one runner and one operation.
    @Test func oneThousandWorkspaceProjectionTiming() throws {
        let models = Array((0..<1_000).map { Self.workspace("k\($0)", id: UInt64($0 + 1)) }.reversed())
        let rows = models.enumerated().map { index, model in
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: model.id), index: index)
        }
        let personal = PersonalStore()
        personal.workspaces = rows
        let ranks = personal.workspaceRanks(session: "local")
        let started = Date()
        for _ in 0..<10 {
            _ = PersonalSidebar.order(models, ranks: ranks)
        }
        let elapsed = Date().timeIntervalSince(started) * 1_000
        print("WORKSPACE-ORDER-BENCH n=1000 runs=10 total_ms=\(String(format: "%.2f", elapsed)) per_pass_ms=\(String(format: "%.2f", elapsed / 10))")
    }

    /// A later row of a key the session already has does not rank: the store's index holds the first.
    @Test func aDuplicateKeyRanksByItsFirstRow() {
        let personal = PersonalStore()
        personal.workspaces = [
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: "a"), index: 5),
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: "b"), index: 3),
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: "a"), index: 0),
        ]
        let models = [Self.workspace("a", id: 1), Self.workspace("b", id: 2)]
        #expect(PersonalSidebar.order(models, ranks: personal.workspaceRanks(session: "local")).map(\.id) == ["b", "a"])
    }

    /// cmuxterm-hq#40729: the sidebar orders a few unplaced workspaces many times per pass while the store holds every
    /// machine's rows. One call costs in the workspaces it orders, not in every session's rows: 2,000 calls of 3
    /// workspaces against 20,000 rows on 10 sessions stay far under one walk of the rows per call.
    @Test func aFewWorkspacesDoNotWalkEverySessionsRows() {
        let personal = PersonalStore()
        personal.workspaces = (0..<20_000).map {
            PersonalWorkspace(sessionID: "s\($0 % 10)", workspaceKey: WorkspaceKey(rawValue: "k\($0)"), index: $0)
        }
        let models = [Self.workspace("k30", id: 1), Self.workspace("new", id: 2), Self.workspace("k10", id: 3)]
        let ranks = personal.workspaceRanks(session: "s0")
        #expect(PersonalSidebar.order(models, ranks: ranks).map(\.id) == ["k10", "k30", "new"])
        let started = Date()
        for _ in 0..<2_000 { _ = PersonalSidebar.order(models, ranks: ranks) }
        let elapsed = Date().timeIntervalSince(started) * 1_000
        print("WORKSPACE-ORDER-FEW-BENCH rows=20000 k=3 runs=2000 total_ms=\(String(format: "%.2f", elapsed))")
        #expect(elapsed < 500)
    }
}
