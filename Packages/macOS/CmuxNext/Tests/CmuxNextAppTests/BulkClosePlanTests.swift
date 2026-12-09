@testable import CmuxNextApp
import CmuxNextAppCore
import CmuxNextDaemon
import Testing

/// `BulkClosePlan`: which objects of one close gesture go in the one `layout.bulk` request (one
/// Reopen Closed step), and `WorkspaceGroupClose.matching`: the undo toast of a bulk workspace
/// close finds its one closed item of several members.
@MainActor struct BulkClosePlanTests {
    private struct Object: Equatable {
        var name: String
        var id: ResourceID?
        var tabs = true
    }

    private let a = Object(name: "a", id: ResourceID("ws_a")), b = Object(name: "b", id: ResourceID("ws_b")),
                c = Object(name: "c", id: ResourceID("ws_c"))

    private func plan(_ objects: [Object], bulk: Bool = true) -> BulkClosePlan<Object> {
        BulkClosePlan(objects, servesBulk: bulk, id: \.id, hasTabs: \.tabs)
    }

    @Test func severalObjectsGoInOneRequest() {
        let plan = plan([a, b, c])
        #expect(plan.bulk.map(\.object) == [a, b, c])
        #expect(plan.bulk.map(\.id) == [ResourceID("ws_a"), ResourceID("ws_b"), ResourceID("ws_c")])
        #expect(plan.each.isEmpty)
    }

    @Test func anEmptyObjectOrOneWithNoIdClosesAlone() {
        let empty = Object(name: "empty", id: ResourceID("ws_e"), tabs: false), unnamed = Object(name: "unnamed", id: nil)
        let plan = plan([a, empty, b, unnamed])
        #expect(plan.bulk.map(\.object) == [a, b])
        #expect(plan.each == [empty, unnamed])
    }

    @Test func oneObjectOrAnOlderDaemonKeepsTheOwnCloses() {
        #expect(plan([a]).bulk.isEmpty)
        #expect(plan([a]).each == [a])
        #expect(plan([a, b], bulk: false).bulk.isEmpty)
        #expect(plan([a, b], bulk: false).each == [a, b])
        // Only one of them can go in a bulk request: no request for one.
        let empty = Object(name: "empty", id: ResourceID("ws_e"), tabs: false)
        #expect(plan([a, empty]).bulk.isEmpty)
        #expect(plan([a, empty]).each == [a, empty])
    }

    @Test func theUndoOfABulkCloseFindsItsOneItemOfSeveralMembers() {
        let bulk = ClosedItem(id: "closed_bulk", kind: .workspace, name: "x", memberNames: ["x", "y", "z"])
        let older = ClosedItem(id: "closed_old", kind: .workspace, name: "x", memberNames: ["x"])
        let found = ClosedItemMatch(names: ["x", "y", "z"], group: nil, fresh: [bulk, older])
        #expect(found.workspaces == ["closed_bulk"])
        #expect(found.missing.isEmpty)
    }

    @Test func theUndoOfAnOlderDaemonsCloseFindsOneItemPerWorkspace() {
        let items = ["x", "y"].map { (name: String) in ClosedItem(id: "closed_\(name)", kind: .workspace, name: name) }
        let found = ClosedItemMatch(names: ["x", "y", "z"], group: nil, fresh: items)
        #expect(found.workspaces == ["closed_x", "closed_y"])
        #expect(found.missing == ["z"], "z has not arrived yet")
    }

    @Test func closedItemMatchPreservesDuplicatesOrderAndScalesTo1200Items() {
        // Duplicate names remove only as many occurrences as matched, preserving remaining order.
        let oneA = ClosedItem(id: "closed_a", kind: .workspace, name: "a", memberNames: ["a"])
        let dupMatch = ClosedItemMatch(names: ["a", "b", "a", "c"], group: nil, fresh: [oneA])
        #expect(dupMatch.workspaces == ["closed_a"])
        #expect(dupMatch.missing == ["b", "a", "c"])

        // 1,200 workspace names matched in O(R) via multiset.
        let names = (0..<1_200).map { "ws-\($0)" }
        let bulkPartial = ClosedItem(id: "closed_bulk_1000", kind: .workspace, name: "ws-0", memberNames: Array(names.prefix(1_000)))
        let partial = ClosedItemMatch(names: names, group: nil, fresh: [bulkPartial])
        #expect(partial.workspaces == ["closed_bulk_1000"])
        #expect(partial.missing == Array(names.dropFirst(1_000)))
    }
}
