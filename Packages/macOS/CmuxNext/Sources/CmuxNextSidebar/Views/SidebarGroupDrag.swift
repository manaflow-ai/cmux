import CoreGraphics

/// A held group drag's state (`SidebarListDrag.group`): the base frozen at lift with its slots, and the slot the card
/// stands in now. The list draws `layout` and nothing else while it is held.
struct SidebarGroupDrag {
    /// What a drop in one slot sends: the list position (the model's reorder) and the document's move.
    struct Drop: Equatable {
        var position: DropPosition
        /// The document's move; nil when the list has no document (the model's reorder takes the position).
        var doc: SidebarDocTarget?
    }

    /// The base (the list without the dragged group, laid out once at lift or again when the model changes under
    /// the drag), its slots and the drop each one makes, worked out where the card is.
    let slots: SidebarGroupDragSlots
    /// The list structure (`SidebarModel.sectionsRevision`) the base was laid out for.
    let revision: UInt64
    /// The slot the card stands in now.
    private(set) var slot: Int
    /// The list as drawn now: made when the card takes a slot, not at every read of it.
    private(set) var layout: SidebarLayout

    /// A drag whose card stands where the group came from.
    @MainActor init(slots: SidebarGroupDragSlots, revision: UInt64) {
        self.slots = slots
        self.revision = revision
        slot = slots.origin
        layout = slots.layout(slot: slots.origin)
    }

    /// Puts the card in `slot`.
    @MainActor mutating func stand(in slot: Int) {
        guard slot != self.slot else { return }
        self.slot = slot
        layout = slots.layout(slot: slot)
    }
}
