import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A held group drag's slots, worked out where the card is (`SidebarGroupDragSlots`), answer as the plan over the
/// whole list does (`SidebarGroupDragPlan`: every block cut, every slot's drop asked for, the whole plan sent to the
/// reducer at each question). Aziz 2026-12-07, about 1,400 workspaces: a group's drag "took a few seconds after the
/// start of the drag gesture to get moving": the whole-list plan is what the lift paid for.
@MainActor @Suite struct SidebarGroupDragSlotsTests {
    typealias Block = SidebarGroupDragPlan.Block

    /// A drop beside a block, taken by one side in `every` (0: by none; 1: by all), the same for a block wherever
    /// it is asked from.
    static func rule(every: Int) -> (Block, Bool) -> SidebarGroupDrag.Drop? {
        { block, after in
            switch block.head.key {
            case .section, .emptySection: guard after else { return nil }
            case .group, .workspace, .item, .block: break
            default: return nil
            }
            guard every > 0, SidebarDragWindowLists.salt(String(describing: block.head.key), after ? 7 : 3) % every == 0 else { return nil }
            return SidebarGroupDrag.Drop(position: DropPosition(section: block.head.section, index: after ? block.nextIndex : block.head.siblingIndex))
        }
    }

    /// The whole list's answers: the plan as a lift made it before the window.
    struct Whole {
        let base: SidebarLayout
        let blocks: [Block]
        let drops: [SidebarGroupDrag.Drop?]
        let plan: SidebarGroupDragPlan

        init(base: SidebarLayout, groupTop: CGFloat, card: CGFloat, rule: (Block, Bool) -> SidebarGroupDrag.Drop?) {
            self.base = base
            let blocks = SidebarGroupDragPlan.blocks(of: base.rows)
            self.blocks = blocks
            drops = (0...blocks.count).map { slot in
                (slot > 0 ? rule(blocks[slot - 1], true) : nil) ?? (slot < blocks.count ? rule(blocks[slot], false) : nil)
            }
            plan = SidebarGroupDragPlan(blocks: blocks, groupTop: groupTop, card: card, lead: 6, trail: 4, allowed: drops.map { $0 != nil })
        }

        /// The window's name for the plan's slot `slot`: the base row its block below starts at.
        func name(_ slot: Int) -> Int { slot < blocks.count ? blocks[slot].row : base.rows.count }
    }

    @Test func everySlotIsTheWholeListsSlot() {
        for (count, every) in [(40, 1), (40, 2), (40, 9), (40, 0), (700, 1), (700, 2), (700, 9), (700, 0)] {
            sweep(count: count, every: every)
        }
    }

    /// Lists of about `count` rows where one block side in `every` takes the drop.
    private func sweep(count: Int, every: Int) {
        for seed in 1...4 {
            var lists = SidebarDragWindowLists(seed: UInt64(seed * 97 + count + every))
            let base = lists.layout(count)
            let card: CGFloat = 4 * 28 + 8
            let groupTop = base.rows[Int.random(in: 0..<base.rows.count, using: &lists.random)].y
            let rule = Self.rule(every: every)
            let whole = Whole(base: base, groupTop: groupTop, card: card, rule: rule)
            let slots = SidebarGroupDragSlots(base: base, groupTop: groupTop, card: card, lead: 6, trail: 4, carried: [], beside: rule)
            #expect(slots.origin == whole.name(whole.plan.origin), "origin, seed \(seed)")
            // Centres all over the list, in no order (a jump starts a new run), and a walk down it (a run grows).
            var centres = (0..<120).map { _ in CGFloat.random(in: -60...(base.totalHeight + 120), using: &lists.random) }
            centres += stride(from: groupTop - 200, through: groupTop + 900, by: 7)
            for centre in centres {
                let expected = whole.plan.slot(cardCentre: centre)
                let name = slots.slot(cardCentre: centre)
                guard name == whole.name(expected) else {
                    Issue.record("centre \(centre): slot \(name), the whole list's \(whole.name(expected)) (seed \(seed), rows \(base.rows.count))")
                    return
                }
                #expect(slots.top(of: name) == whole.plan.top(of: expected), "top, centre \(centre), seed \(seed)")
                #expect(slots.drop(at: name) == whole.drops[expected], "drop, centre \(centre), seed \(seed)")
            }
            let last = whole.plan.slot(cardCentre: groupTop + 300)
            #expect(slots.layout(slot: whole.name(last)) == whole.plan.layout(base, slot: last), "the drawn list, seed \(seed)")
        }
    }

    /// A run of the list's rows cut where a block starts gives the list's own blocks for those rows.
    @Test func aRunsBlocksAreTheListsBlocks() {
        var lists = SidebarDragWindowLists(seed: 11)
        let base = lists.layout(300)
        let all = SidebarGroupDragPlan.blocks(of: base.rows)
        let starts = base.rows.indices.filter { SidebarGroupDragPlan.startsBlock(base.rows[$0].standingHeader ?? base.rows[$0]) }
        #expect(starts.count > 20)
        for (low, high) in zip(starts, starts.dropFirst(5)) {
            let run = SidebarGroupDragPlan.blocks(of: base.rows[low..<high], from: low)
            #expect(run == all.filter { $0.row >= low && $0.row < high }, "rows \(low)..<\(high)")
        }
    }
}
