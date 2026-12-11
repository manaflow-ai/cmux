import AppKit
import CmuxNextDesign

/// Where a held sidebar drag would drop, as the trackpad tick reads it (`DragReorderHaptics`): each change of it is
/// one tap, the moment the rows spring past the card. Every drag look (`SidebarListView.showDragLayout`) feeds it, so
/// a workspace or row reorder, a group drag, a pinned tile or row, drop-to-pin and an empty section's zone all tick by
/// the one rule.
struct SidebarDragSlot: Hashable {
    /// The list's gap or highlight (a position, into a group, onto a row).
    var target: DropTarget?
    /// The gap among a block's items (a Pinned or custom section's tiles or rows).
    var block: SidebarBlockGap?
    /// A held group drag's top-level slot.
    var groupSlot: Int?
    /// Drop-to-pin: the band section and index that would take the rows (not its frame, which moves with layout).
    var pin: PinSlot?
    /// The empty section whose zone the drag opened.
    var zone: String?

    struct PinSlot: Hashable {
        var section: LayoutSectionID
        var index: Int
    }

    /// The drag's slot now; nil while it shows no drop at all (a refused place), which taps nothing.
    init?(_ drag: SidebarListDrag) {
        self.init(
            target: drag.target,
            block: drag.blockTarget,
            groupSlot: drag.group?.slot,
            pin: drag.pinTarget.map { PinSlot(section: $0.section, index: $0.index) },
            zone: drag.openZone
        )
    }

    init?(target: DropTarget?, block: SidebarBlockGap?, groupSlot: Int?, pin: PinSlot?, zone: String?) {
        guard target != nil || block != nil || groupSlot != nil || pin != nil else { return nil }
        self.target = target
        self.block = block
        self.groupSlot = groupSlot
        self.pin = pin
        self.zone = zone
    }

    /// `.alignment` for a move to the next place at the same depth; `.levelChange` when the drop changes depth or
    /// surface: into or out of a group, onto a row (grouping), between the list and a block, into or out of the pin
    /// band (or another pin section), or into an empty section's zone.
    static func pattern(_ previous: Self, _ next: Self) -> NSHapticFeedbackManager.FeedbackPattern {
        guard previous.pin?.section == next.pin?.section,
              (previous.pin == nil) == (next.pin == nil),
              previous.zone == next.zone,
              previous.block?.section == next.block?.section,
              (previous.block == nil) == (next.block == nil),
              previous.level == next.level else { return .levelChange }
        return .alignment
    }

    /// The list depth the drop sits at: a section's top level, a group (by id), or a highlight that groups.
    private var level: Level {
        switch target {
        case let .position(position)?: position.group.map(Level.group) ?? .top(position.section)
        case let .intoGroup(group)?: .into(group)
        case .ontoWorkspace?: .onto
        case nil: .none
        }
    }

    private enum Level: Hashable {
        case none, onto
        case top(SectionID)
        case group(GroupID)
        case into(GroupID)
    }
}
