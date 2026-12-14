import CmuxNextCompat
@testable import CmuxNextSidebar
import Foundation
import Testing

/// What a held group drag asks of the reducer when its slots are worked out where the card is
/// (`SidebarGroupDragSlots`, each drop asked of the document's windowed geometry): the same in a long list as in a
/// short one. `SidebarGroupDragLiftCostTests` counts the same through the list's own lift. Counts, not times.
@MainActor @Suite(.serialized) struct SidebarGroupDragSlotsCostTests {
    /// The reducer calls and bytes of one group's lift and 60 pointer moves over a list of `count` workspaces: the
    /// slots as the list makes them (`SidebarListView.groupDrag`), each drop asked of the document's geometry.
    static func drag(_ count: Int) -> BridgeByteMeter.Reading {
        let base = SidebarLayout.make(sections: SidebarGroupDragLiftCostTests.sections(count), metrics: .standard, options: SidebarLayoutOptions())
        let doc = SidebarGroupDragLiftCostTests.doc()
        let top = base.row(for: .group(GroupID("lc-big")))?.y ?? 0
        return SidebarGroupDragLiftCostTests.measure {
            let geometry = doc.geometry(base, width: 240, acceptance: [:])
            let slots = SidebarGroupDragSlots(base: base, groupTop: top, card: 120, lead: 6, trail: 4, carried: []) { block, after in
                let key: String? = switch block.head.key {
                case .section, .emptySection: after ? doc.section(block.head.section) : nil
                default: doc.item(block.head.key)
                }
                guard let key, let target = geometry.beside(row: block.row, key: key, after: after)?.target else { return nil }
                return SidebarGroupDrag.Drop(position: DropPosition(section: block.head.section, index: block.nextIndex), doc: target)
            }
            for step in 0..<60 { _ = slots.layout(slot: slots.slot(cardCentre: top + 60 + 3 * CGFloat(step))) }
        }
    }

    @Test func aLiftAndItsMovesAskTheReducerNoMoreInALongerList() {
        _ = Self.drag(100) // the reducer's first call
        let small = Self.drag(200), large = Self.drag(4000)
        print("GROUP-LIFT-COST slots rows=200 \(small.summary)")
        print("GROUP-LIFT-COST slots rows=4000 \(large.summary)")
        #expect(small.calls > 0, "the drag asks the reducer")
        #expect(large.calls <= small.calls + 4, "calls: \(large.calls) at 4,000 rows, \(small.calls) at 200")
        // The same blocks near the card at both sizes; a longer list's numbers have more digits.
        #expect(large.sent <= small.sent * 3 / 2 + 1024, "bytes sent: \(large.sent) at 4,000 rows, \(small.sent) at 200")
    }
}
