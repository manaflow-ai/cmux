import Foundation
import Testing
@testable import CmuxMobileLive

/// What the session timeline says one reply of a whole-list read carried (`WorkspaceListTimeline.counted`).
@Suite struct WorkspaceListTimelineCountTests {
    private func reply(_ data: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
    }

    /// A catch-up's rows are under `changed`: the timeline said "page 14, rows 0, 254 KB" for one that
    /// carried a third of the list (daemon restart, 2026-12-11).
    @Test func aCatchUpsChangedRowsAreCounted() throws {
        let catchUp = try reply(["delta": true, "epoch": "e", "seq": 9, "workspaces": [] as [Any], "removed": [4],
                                 "changed": [["id": 1], ["id": 2], ["id": 3]]])
        #expect(WorkspaceListTimeline.counted(catchUp) == .init(rows: 3, catchUp: true))
    }

    @Test func aPagesRowsAreCountedAsBefore() throws {
        let page = try reply(["workspaces": [["id": 1], ["id": 2]], "total": 40, "next": 2])
        #expect(WorkspaceListTimeline.counted(page) == .init(rows: 2, total: 40))
        let expired = try reply(["snapshot_expired": true, "workspaces": [] as [Any], "total": 40])
        #expect(WorkspaceListTimeline.counted(expired) == .init(expired: true, total: 40))
        #expect(WorkspaceListTimeline.counted(Data("{\"ok\":false}".utf8)) == .init())
    }
}
