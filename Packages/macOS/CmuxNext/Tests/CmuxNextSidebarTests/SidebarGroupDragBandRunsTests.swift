import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A held group drag over a Pinned band that draws runs of pinned workspaces between its groups (block rows,
/// `SidebarBandRuns`). These answers need the reducer to know a block row (`sidebar_group_drag.rs`, row kind
/// `block`): a library that reads the kind as "other" counts a run as a node of its band, and the indexes under a
/// run are one too far. The suite is its own so that it reads by itself where the linked library is older.
@MainActor @Suite struct SidebarGroupDragBandRunsTests {
    typealias Slots = SidebarGroupDragSlotsTests

    /// A band whose pinned workspaces draw in runs between its groups (block rows, `SidebarBandRuns`). A run is no
    /// node of its band, so its block names the node it stands before on both of its sides: a group from another
    /// window dropped under a run took the index after that node, one place too far (the row's kind did not travel
    /// to the reducer, which counted the run as a node). The kind travels in a window's rows and blocks too, and a
    /// window's slots over a band are the whole list's.
    @Test func aBandsRunsAreBlocksInAWindowAsInTheWholeList() {
        var lists = SidebarDragWindowLists(seed: 4_211)
        let base = lists.layoutUnderABand(60)
        let all = SidebarGroupDragPlan.blocks(of: base.rows)
        let runs = all.filter { SidebarBandOrderLayoutTests.isBlock($0.head.key) }
        #expect(runs.map(\.head.key) == [.block("sec_pinned"), .block("sec_pinned|after:pg-a"), .block("sec_pinned|after:pg-b")])
        #expect(runs.map(\.head.siblingIndex) == [0, 1, 2])
        #expect(runs.map(\.nextIndex) == [0, 1, 2], "under a run the next node is the one the run stands before")
        let groups = all.filter { if case .group = $0.head.key { $0.head.section == SidebarBandOrderLayoutTests.band } else { false } }
        #expect(groups.map(\.nextIndex) == [1, 2], "under a group the next node is the one after it")
        // A run of the list cut where a block starts gives the list's own blocks: the kind travels in a window's rows.
        let starts = base.rows.indices.filter { SidebarGroupDragPlan.startsBlock(base.rows[$0].standingHeader ?? base.rows[$0]) }
        #expect(starts.count > 8)
        for (low, high) in zip(starts, starts.dropFirst(3)) {
            let run = SidebarGroupDragPlan.blocks(of: base.rows[low..<high], from: low)
            #expect(run == all.filter { $0.row >= low && $0.row < high }, "rows \(low)..<\(high)")
        }
        // A group from another window dropped under the run that follows `pg-a` lands before `pg-b`, as one dropped
        // right under `pg-a` does.
        guard runs.count == 3 else { return }
        #expect(SidebarGroupDragPlan.externalDrop(at: runs[1].range.upperBound - 1, in: all)
            == .newWorkspace(section: SidebarBandOrderLayoutTests.band, group: nil, index: 1))
        // Slots: the card lifted from each of the band's groups and from the list's last row, over the band and past it.
        let card: CGFloat = 4 * 28 + 8
        let tops = [base.row(for: .group(GroupID("pg-a")))?.y, base.row(for: .group(GroupID("pg-b")))?.y, base.rows.last?.y].compactMap(\.self)
        #expect(tops.count == 3)
        for every in [1, 2, 0] {
            let rule = Slots.rule(every: every)
            for groupTop in tops {
                let whole = Slots.Whole(base: base, groupTop: groupTop, card: card, rule: rule)
                let slots = SidebarGroupDragSlots(base: base, groupTop: groupTop, card: card, lead: 6, trail: 4, carried: [], beside: rule)
                #expect(slots.origin == whole.name(whole.plan.origin), "origin, group top \(groupTop), every \(every)")
                for centre in stride(from: CGFloat(-60), through: 700, by: 5) {
                    let expected = whole.plan.slot(cardCentre: centre)
                    let name = slots.slot(cardCentre: centre)
                    guard name == whole.name(expected) else {
                        Issue.record("centre \(centre): slot \(name), the whole list's \(whole.name(expected)) (group top \(groupTop), every \(every))")
                        return
                    }
                    #expect(slots.top(of: name) == whole.plan.top(of: expected), "top, centre \(centre), every \(every)")
                    #expect(slots.drop(at: name) == whole.drops[expected], "drop, centre \(centre), every \(every)")
                }
            }
        }
    }
}
