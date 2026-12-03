public import CoreGraphics
import CmuxNextWindowRules

/// Where a dragged tab lands relative to groups.
public struct TabGroupDropResolution: Equatable, Sendable {
    /// Insertion index among the tabs (chips excluded) of the entries.
    public var index: Int
    /// Group the tab joins at that position, nil for ungrouped.
    public var groupID: TabGroupID?

    public init(index: Int, groupID: TabGroupID?) {
        self.index = index
        self.groupID = groupID
    }
}

/// Drop math for tabs and whole groups over a strip that has groups, asked of Rust
/// (cmux-layout-reducer `drop_rules`, ops `drop_tab_over_groups` and `drop_group_over_groups`).
///
/// `entries` are the unpinned layout slots in display order without the
/// dragged item (chips included, the drop gap excluded). Only their widths,
/// group ids, and chip/collapsed flags matter: positions are recomputed from
/// `start`, because the real slots still contain the dragged item's space.
public struct TabGroupDropMath {
    public init() {}

    private struct Slot: Encodable {
        var width: Double, group: String?, isGroupChip: Bool, isCollapsed: Bool
        init(_ slot: TabLayoutSlot) {
            width = Double(slot.width)
            group = slot.groupID?.rawValue
            isGroupChip = slot.isGroupChip
            isCollapsed = slot.isCollapsed
        }
    }

    private struct Request: Encodable {
        var entries: [Slot], start: Double, draggedMinX: Double, currentGroup: String?, hysteresis: Double
    }

    /// Resolves index and group membership for a dragged tab probed at
    /// `draggedMinX` (the card's leading edge for a reorder within one strip,
    /// the pointer for a tab dropped from elsewhere). The nearest candidate
    /// edge wins; the trailing edge of a group holds the current membership
    /// until the probe passes it by `hysteresis`; positions inside a collapsed
    /// group are never chosen.
    public static func resolveTab(
        entries: [TabLayoutSlot],
        start: CGFloat,
        draggedMinX: CGFloat,
        currentGroup: TabGroupID?,
        hysteresis: CGFloat
    ) -> TabGroupDropResolution {
        struct Reply: Decodable { var index: Int, group: String? }
        let request = Request(entries: entries.map(Slot.init), start: Double(start), draggedMinX: Double(draggedMinX),
                              currentGroup: currentGroup?.rawValue, hysteresis: Double(hysteresis))
        guard let reply = WindowRules().call("drop_tab_over_groups", request, as: Reply.self) else {
            return TabGroupDropResolution(index: 0, groupID: nil)
        }
        return TabGroupDropResolution(index: reply.index, groupID: reply.group.map(TabGroupID.init))
    }

    /// Unit index for a whole group whose leading edge is at `draggedMinX`
    /// (a unit is an ungrouped tab, or a chip with all its members), and the
    /// matching tab insertion index among the entries' tabs.
    public static func resolveGroup(entries: [TabLayoutSlot], start: CGFloat, draggedMinX: CGFloat) -> (unitIndex: Int, tabIndex: Int) {
        struct Reply: Decodable { var unitIndex: Int, tabIndex: Int }
        let request = Request(entries: entries.map(Slot.init), start: Double(start), draggedMinX: Double(draggedMinX),
                              currentGroup: nil, hysteresis: 0)
        guard let reply = WindowRules().call("drop_group_over_groups", request, as: Reply.self) else { return (0, 0) }
        return (reply.unitIndex, reply.tabIndex)
    }
}
