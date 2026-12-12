import AppKit

// A dropped card on its way to its slot: the frames a reload and a landing read to tell which rows lie under it
// (`isUnderCard`).
extension SidebarListViewComponents {
    /// Where a dropped card is drawn while it settles or flies (list coordinates): its whole path, from where its
    /// flight began to its slot (the frame jumps to the slot at once; the layer flies there); none otherwise.
    var flyingCardFrames: [NSRect] {
        [settling?.drag, landing].compactMap { $0 }.filter { $0.lift.superview === self }.map { drag in
            drag.flightStart.map { $0.union(drag.lift.frame) } ?? drag.lift.frame
        }
    }
}
