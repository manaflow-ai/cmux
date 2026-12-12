import CmuxNextLayout
import Testing

/// A membership turn ran the registry's rule twice: `reconcile`, then `order` with the same order of the daemons'
/// workspaces (`WindowManager.transition`). Each run carries every window's list to the rule and reads every list back.
/// A reconcile orders every window like that order itself, so the run after it changes nothing. These keep that true
/// for what a reconcile does (closed workspaces dropped, new ones filed in a claimed window, a new window or the most
/// recent one, a held one left out, an id no daemon lists kept), at 15 and at 1,500 workspaces: with it, a membership
/// turn may leave the second run out.
@Suite struct WindowRegistryReconcileOrdersTests {
    /// Two windows that list `count` workspaces between them, each list against the daemons' order, and one id no
    /// daemon lists; `live` is the daemons' order.
    private func registry(_ count: Int) -> (registry: WindowRegistry, live: [String]) {
        let first = stride(from: 0, to: count, by: 2).map { "ws\($0)" }
        let second = stride(from: 1, to: count, by: 2).map { "ws\($0)" }
        var registry = WindowRegistry()
        _ = registry.openWindow(id: "a", workspaceIDs: Array(first.reversed()) + ["unlisted"])
        _ = registry.openWindow(id: "b", workspaceIDs: Array(second.reversed()))
        return (registry, (0..<count).map { "ws\($0)" })
    }

    @Test(arguments: [15, 1_500])
    func anOrderPassAfterAReconcileChangesNothing(count: Int) {
        var (registry, live) = registry(count)
        // The daemons' order with four new workspaces in it: one claimed for window b, one for a window not open yet,
        // one nobody claimed and one held. Two listed workspaces closed: the daemons list them no more (an id still in
        // the order is live to the rule, which files it again as an orphan).
        let closed: Set<String> = ["ws0", "ws1"]
        var order = live.filter { !closed.contains($0) }
        order.insert("claimed", at: count / 2)
        order.insert("opens", at: 1)
        order += ["orphan", "held"]
        registry.reconcile(live: order, dead: closed, placements: ["claimed": "b", "opens": "c"], held: ["held"], fallbackWindow: "a")
        #expect(registry.owner(of: "claimed") == "b", "fixture: the claimed workspace is not in its window")
        #expect(registry.owner(of: "held") == nil && registry.owner(of: "ws0") == nil, "fixture: a held or closed workspace is listed")

        var again = registry
        again.order(like: order)
        #expect(again == registry, "an order pass after a reconcile moved a workspace, at \(count) workspaces")

        // And the lists are in the daemons' order: each window's live workspaces in the order's sequence.
        var rank: [String: Int] = [:]
        for (index, id) in order.enumerated() { rank[id] = index }
        for window in registry.windows {
            let ranks = window.workspaceIDs.compactMap { rank[$0] }
            #expect(ranks == ranks.sorted(), "window \(window.id) is not in the daemons' order after a reconcile, at \(count) workspaces")
        }
    }

    @Test(arguments: [15, 1_500])
    func anOrderPassAfterAReconcileThatChangesNoMembershipChangesNothing(count: Int) {
        // The turn after a create's own: every workspace has its window, only the daemons' order differs from the lists.
        var (registry, live) = registry(count)
        let order = Array(live.reversed())
        registry.reconcile(live: order, dead: [], fallbackWindow: "a")
        var again = registry
        again.order(like: order)
        #expect(again == registry, "an order pass after a reconcile moved a workspace, at \(count) workspaces")
        #expect(registry.window("a")?.workspaceIDs.last == "unlisted", "an id no daemon lists did not keep its place after the ordered ones")
    }

    /// The store leaves the order pass out only after a step that ordered the lists itself (`after`), and only while no
    /// window lists a guest: a list takes its guests at its end, out of the daemons' order. Every other step (a move, a
    /// new window, a gather, a shared space) says nothing and sends every live id through the rule, as before the skip.
    @MainActor @Test(arguments: [15, 1_500])
    func theOrderPassIsLeftOutOnlyAfterAnOrderedStepWithNoGuest(count: Int) throws {
        var (registry, live) = registry(count)
        registry.reconcile(live: live, dead: [], fallbackWindow: "a")
        let store = WindowRegistryStore()

        let ordered = registry
        store.order(&registry, like: live, after: true)
        #expect(store.takeMembershipWork().orderedIDs == 0, "an ordered step with no guest sent ids through the order rule, at \(count) workspaces")
        #expect(registry == ordered, "the pass that was left out changed the registry, at \(count) workspaces")

        store.order(&registry, like: live)
        #expect(store.takeMembershipWork().orderedIDs == live.count, "a step that did not order the lists skipped the order pass, at \(count) workspaces")

        // Window a lists a workspace window b owns (two windows on one space).
        registry.setGuests(["ws1"], of: "a")
        try #require(registry.window("a")?.guests.contains("ws1") == true, "fixture: window a lists no guest")
        store.order(&registry, like: live, after: true)
        #expect(store.takeMembershipWork().orderedIDs == live.count, "with a guest listed, an ordered step skipped the order pass, at \(count) workspaces")
    }
}
