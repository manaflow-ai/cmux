@testable import CmuxNextSidebar
import Testing

@Suite @MainActor struct SidebarWorkspaceOrderTests {
    private func makeOrder() -> SidebarWorkspaceOrder {
        let machine = SidebarMachine(id: .local, name: "Mac", kind: .local)
        let nodes: [SidebarNode] = ["a", "b", "c", "a"].map {
            .workspace(SidebarWorkspace(id: WorkspaceID($0), title: $0))
        }
        return SidebarWorkspaceOrder([SidebarSection(kind: .machine(machine), nodes: nodes)])
    }

    @Test func preservesUnlistedSlotsAndRepeatedMembers() {
        let order = makeOrder()
        #expect(order.ids.map(\.rawValue) == ["a", "b", "c"])
        #expect(order.ordering([]) == [])
        #expect(order.ordering(["outside", "other"]) == ["outside", "other"])
        #expect(order.ordering(["a", "outside", "a", "b", "c"]) == ["a", "outside", "a", "b", "c"])
        #expect(order.ordering(["c", "outside", "b", "a", "a"]) == ["a", "outside", "a", "b", "c"])
        #expect(order.ordering(["a", "outside", "c", "b"]) == ["a", "outside", "b", "c"])
    }

    @Test func orderingMatchesTheSlotAndSortOracle() {
        let order = makeOrder()
        let alphabet = ["a", "b", "c", "outside"]
        let positions = Dictionary(uniqueKeysWithValues: order.ids.enumerated().map { ($0.element.rawValue, $0.offset) })
        func check(_ members: [String], remaining: Int) {
            let slots = members.indices.filter { positions[members[$0]] != nil }
            let sorted = slots.map { members[$0] }.sorted { (positions[$0] ?? 0) < (positions[$1] ?? 0) }
            var expected = members
            for (slot, id) in zip(slots, sorted) { expected[slot] = id }
            #expect(order.ordering(members) == expected)
            if remaining > 0 {
                for id in alphabet { check(members + [id], remaining: remaining - 1) }
            }
        }
        check([], remaining: 5)
    }
}
