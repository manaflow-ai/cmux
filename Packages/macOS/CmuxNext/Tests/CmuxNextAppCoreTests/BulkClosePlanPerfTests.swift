import CmuxNextAppCore
import CmuxNextDaemon
import Testing

@MainActor
struct BulkClosePlanPerfTests {
    private struct Item: Equatable {
        var name: String
        var id: ResourceID?
        var hasTabs: Bool
    }

    @Test func bulkClosePlanEvaluatesIdAtMostOncePerObject() {
        let items = [
            Item(name: "a", id: ResourceID(rawValue: "ws_a"), hasTabs: true),
            Item(name: "empty", id: ResourceID(rawValue: "ws_empty"), hasTabs: false),
            Item(name: "b", id: ResourceID(rawValue: "ws_b"), hasTabs: true),
            Item(name: "unnamed", id: nil, hasTabs: true),
            Item(name: "c", id: ResourceID(rawValue: "ws_c"), hasTabs: true),
        ]
        var idCalls = 0
        let plan = BulkClosePlan(items, servesBulk: true, id: { item in
            idCalls += 1
            return item.id
        }, hasTabs: \.hasTabs)

        #expect(idCalls == 4)
        #expect(plan.bulk.map(\.object.name) == ["a", "b", "c"])
        #expect(plan.bulk.map(\.id) == [ResourceID(rawValue: "ws_a"), ResourceID(rawValue: "ws_b"), ResourceID(rawValue: "ws_c")])
        #expect(plan.each.map(\.name) == ["empty", "unnamed"])
    }

    @Test func bulkClosePlanSkipsScanWhenBulkUnsupportedOrSingleton() {
        let items = [
            Item(name: "a", id: ResourceID(rawValue: "ws_a"), hasTabs: true),
            Item(name: "b", id: ResourceID(rawValue: "ws_b"), hasTabs: true),
        ]
        var idCalls = 0
        let unsupported = BulkClosePlan(items, servesBulk: false, id: { item in
            idCalls += 1
            return item.id
        }, hasTabs: \.hasTabs)
        #expect(idCalls == 0)
        #expect(unsupported.bulk.isEmpty)
        #expect(unsupported.each == items)

        let singleton = BulkClosePlan([items[0]], servesBulk: true, id: { item in
            idCalls += 1
            return item.id
        }, hasTabs: \.hasTabs)
        #expect(idCalls == 0)
        #expect(singleton.bulk.isEmpty)
        #expect(singleton.each == [items[0]])
    }

    @Test func closedItemMatchPreservesDuplicateNameOrderAndFindsGroup() {
        let groupRecord = ClosedItem(
            id: "closed_group",
            kind: .workspace,
            name: "Team",
            group: ClosedItem.Group(id: "grp_1", name: "Team")
        )
        let firstBulk = ClosedItem(
            id: "closed_1",
            kind: .workspace,
            name: "api",
            memberNames: ["api", "web"]
        )
        let singleNilName = ClosedItem(
            id: "closed_empty",
            kind: .workspace,
            name: nil
        )
        let unrelatedTab = ClosedItem(
            id: "closed_tab",
            kind: .tab,
            name: "api"
        )
        let secondSingle = ClosedItem(
            id: "closed_2",
            kind: .workspace,
            name: "docs"
        )

        let match = ClosedItemMatch(
            names: ["api", "docs", "api", "web", "", "missing"],
            group: "grp_1",
            fresh: [unrelatedTab, groupRecord, firstBulk, singleNilName, secondSingle]
        )

        #expect(match.workspaces == ["closed_1", "closed_empty", "closed_2"])
        #expect(match.missing == ["api", "missing"])
        #expect(match.group == "closed_group")
    }

    @Test func closedItemMatchHandlesAllMatchedAndNoneMatched() {
        let bulk = ClosedItem(
            id: "closed_all",
            kind: .workspace,
            name: "a",
            memberNames: ["a", "b"]
        )
        let allMatched = ClosedItemMatch(names: ["a", "b"], group: nil, fresh: [bulk])
        #expect(allMatched.workspaces == ["closed_all"])
        #expect(allMatched.missing.isEmpty)
        #expect(allMatched.group == nil)

        let noneMatched = ClosedItemMatch(names: ["x", "y"], group: "grp_missing", fresh: [bulk])
        #expect(noneMatched.workspaces.isEmpty)
        #expect(noneMatched.missing == ["x", "y"])
        #expect(noneMatched.group == nil)
    }
}
