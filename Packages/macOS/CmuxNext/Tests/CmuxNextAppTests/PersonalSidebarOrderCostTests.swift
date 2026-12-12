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
        let byKey = Dictionary(rows.filter { $0.sessionID == "local" }.map { ($0.workspaceKey.rawValue, $0) },
                               uniquingKeysWith: { first, _ in first })
        let ordered = PersonalSidebar.order(models, rows: byKey, orderedRows: personal.workspacesInOrder)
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
        let byKey = Dictionary(rows.map { ($0.workspaceKey.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
        let started = Date()
        for _ in 0..<10 {
            _ = PersonalSidebar.order(models, rows: byKey, orderedRows: personal.workspacesInOrder)
        }
        let elapsed = Date().timeIntervalSince(started) * 1_000
        print("WORKSPACE-ORDER-BENCH n=1000 runs=10 total_ms=\(String(format: "%.2f", elapsed)) per_pass_ms=\(String(format: "%.2f", elapsed / 10))")
    }

    /// Leo, 2026-11-29: "cmux is chugging rn". A pass that changes neither the personal rows nor a machine's list answers
    /// from the memo: the walk runs once per change, not once per pass (650 machines x every pass on his NIGHTLY).
    @Test func aRepeatedPassReusesTheOrderUntilTheRowsOrTheListChange() throws {
        let models = Array((0..<1_000).map { Self.workspace("k\($0)", id: UInt64($0 + 1)) }.reversed())
        let personal = PersonalStore()
        personal.workspaces = models.enumerated().map { index, model in
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: model.id), index: index)
        }
        let first = personal.ordered(models, session: "local")
        for _ in 0..<50 { #expect(personal.ordered(models, session: "local").map(\.id) == first.map(\.id)) }
        #expect(personal.orderBuilds == 1, "50 unchanged passes walked the list \(personal.orderBuilds - 1) more times")

        // A smaller list is a change: the order is walked again and drops the gone workspace.
        #expect(personal.ordered(Array(models.dropFirst()), session: "local").count == 999)
        #expect(personal.orderBuilds == 2)
        // New personal rows are a change too: reversed positions reverse the order.
        personal.workspaces = models.enumerated().map { index, model in
            PersonalWorkspace(sessionID: "local", workspaceKey: WorkspaceKey(rawValue: model.id), index: models.count - index)
        }
        #expect(personal.ordered(models, session: "local").map(\.id) == Array(first.map(\.id).reversed()))
        #expect(personal.orderBuilds == 3)
        // Unchanged again: the memo answers, and its answer matches a fresh walk.
        let rows = personal.workspaces(session: "local"), orderedRows = personal.workspacesInOrder(session: "local")
        #expect(personal.ordered(models, session: "local").map(\.id) == PersonalStore.order(models, rows: rows, orderedRows: orderedRows).map(\.id))
        #expect(personal.orderBuilds == 3)

        let started = Date()
        for _ in 0..<10 { _ = personal.ordered(models, session: "local") }
        let elapsed = Date().timeIntervalSince(started) * 1_000
        print("WORKSPACE-ORDER-MEMO n=1000 runs=10 total_ms=\(String(format: "%.2f", elapsed)) per_pass_ms=\(String(format: "%.2f", elapsed / 10))")
    }
}
