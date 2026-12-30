public import CoreGraphics
import Foundation

/// Pure rules of the profile bar: visibility, stepping, and drag reorder.
public nonisolated enum ProfileBarLogic {
    /// Whether the person has spaces to show: two or more. Spaces stay out of
    /// sight until then (Lawrence 2026-11-20: "hide spaces by default, but
    /// people can still cmd shift p new space"): a lone space shows no strip,
    /// and the menus leave the space rows out (`SpacesMenuVisibility`, CmuxNextSidebarActions); the
    /// command palette, keys, CLI and MCP keep every space action, and the
    /// second space brings it all back. Replaces the 2026-11-01 rule (#30232)
    /// that kept a lone space's dot and its + in the bottom strip.
    public static func isVisible(profileCount: Int) -> Bool { profileCount > 1 }

    /// The profile `delta` steps from `current` (swipe, next/previous),
    /// clamped at the ends (no wrap). Nil when nothing changes. With no
    /// current space in `order` (none yet, or it was just deleted) the strip
    /// is entered from its ends: Next lands on the first space and Previous
    /// on the last, so no step skips the first space or does nothing.
    public static func step(from current: ProfileKey?, by delta: Int, in order: [ProfileKey]) -> ProfileKey? {
        struct Request: Encodable { let op = "step"; var current: Int?, delta: Int, count: Int }
        guard !order.isEmpty, delta != 0 else { return nil }
        let request = Request(current: current.flatMap { order.firstIndex(of: $0) }, delta: delta, count: order.count)
        return RowContentFFI.call(request, as: RowContentFFI.Index.self)?.index.flatMap { order.indices.contains($0) ? order[$0] : nil }
    }

    /// The strip of spaces in a bar `width` wide (cx-5k3r, Lawrence
    /// 2026-10-08: "center spaces in bottom; spaces should show better").
    /// The dots are centered on `center` (the sidebar's middle, in bar
    /// coordinates) and clamped into the bar, never starting before
    /// `minLeading` and always leaving one `plus` slot after them: the "+"
    /// (shown on hover) sits right after the last dot, as far from it as the
    /// dots are from each other, so it never moves them and never leaves the
    /// bar (Lawrence 2026-10-21: "new space plus button needs to be right next
    /// to the last space too"). When the
    /// spaces do not fit at `slot` each, every slot narrows to fit down to
    /// `fullMinimum`; below that the strip turns compact: the active space
    /// keeps a full slot and the others share the rest as small dots, at least
    /// `compactMinimum` each. A strip that still does not fit scrolls: it
    /// starts at `minLeading` and shifts left just enough to keep the active
    /// space in view, so stepping through the spaces scrolls the row. The "+"
    /// is always there (Leo 2026-11-03: "why do we not just have the plus to
    /// the right of the center circle? always to the rightmost of the circles,
    /// maybe with the horizontal scrollbar?"): right after the last dot, and on
    /// a scrolled strip pinned to the bar's trailing edge, or with
    /// `plusRidesContent` at the end of the scrolled dots (a gallery choice).
    public static func strip(count: Int, active: Int?, width: Double, center: Double, minLeading: Double = 0,
                             slot: Double, plus: Double, fullMinimum: Double, compactMinimum: Double,
                             plusRidesContent: Bool = false) -> SpaceStrip {
        let request = StripWire(count: count, active: active, width: width, center: center, min_leading: minLeading, slot: slot,
                                plus: plus, full_minimum: fullMinimum, compact_minimum: compactMinimum,
                                plus_rides_content: plusRidesContent)
        guard let reply = RowContentFFI.call(request, as: StripWire.Reply.self) else {
            return SpaceStrip(slots: [], plus: (max(minLeading, width - plus), plus), compact: false)
        }
        return SpaceStrip(slots: reply.slots.map { ($0.x, $0.width) }, plus: (reply.plus.x, reply.plus.width),
                          compact: reply.compact, scrolled: reply.scrolled)
    }

    /// The hover background of a space (F2): its slot inset by `inset` on
    /// every side, at most as tall as it is wide, centered in the slot.
    public static func chipRect(slot: CGRect, inset: CGFloat) -> CGRect {
        struct Rect: Codable { var x, y, width, height: Double }
        struct Request: Encodable { let op = "chip_rect"; var slot: Rect, inset: Double }
        let sent = Rect(x: slot.minX, y: slot.minY, width: slot.width, height: slot.height)
        guard let rect = RowContentFFI.call(Request(slot: sent, inset: inset), as: Rect.self) else { return .zero }
        return CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    /// The position a dot dragged from slot `from` takes when its center is at `x`, given the
    /// dots' center x positions in order (the dragged dot's own included).
    ///
    /// The dragged dot passes a dot on reaching its center, from either side. The strip clamps
    /// the dragged dot between the first and last centers, so a rule that needed it strictly
    /// beyond a center (the old `firstIndex { x < center }`) never passed the first dot, and no
    /// drag put a space first.
    public static func dropPosition(from: Int, x: Double, centers: [Double]) -> Int {
        struct Request: Encodable { let op = "drop_position"; var from: Int, x: Double, centers: [Double] }
        return RowContentFFI.call(Request(from: from, x: x, centers: centers), as: RowContentFFI.Index.self)?.index ?? from
    }

    /// The `move-profile` index (an index into the order before removal) that puts the space at
    /// `from`, of `count` spaces, into position `to`: one past the target when it moves right.
    ///
    /// The drag, Move Left/Right, Move to Start/End and Move to Position all send this index.
    /// - Parameters:
    ///   - from: The space's current position.
    ///   - to: The position it should take.
    ///   - count: How many spaces the strip shows.
    ///   - allowsStay: Whether `to == from` is a (no-op) move rather than a refusal; Move to
    ///     Position allows it, the edge moves refuse it ("already at the edge").
    /// - Returns: The insertion index, or nil when `to` is off the strip or a refused stay.
    public static func moveInsertion(from: Int, to: Int, count: Int, allowsStay: Bool = false) -> Int? {
        struct Request: Encodable { let op = "move_insertion"; var from, to, count: Int, allows_stay: Bool }
        let request = Request(from: from, to: to, count: count, allows_stay: allowsStay)
        return RowContentFFI.call(request, as: RowContentFFI.Index.self)?.index
    }

    /// The final position a dragged dot at `from` lands in after insertion
    /// at `index` (for local optimistic order). Nil when it does not move.
    public static func finalIndex(from: Int, insertion index: Int, count: Int) -> Int? {
        struct Request: Encodable { let op = "final_index"; var from, index, count: Int }
        return RowContentFFI.call(Request(from: from, index: index, count: count), as: RowContentFFI.Index.self)?.index
    }

    /// `strip`'s request and answer.
    private struct StripWire: Encodable {
        struct Slot: Decodable { var x, width: Double }
        struct Reply: Decodable { var slots: [Slot], plus: Slot, compact, scrolled: Bool }
        let op = "strip"
        var count: Int, active: Int?, width, center, min_leading, slot, plus, full_minimum, compact_minimum: Double
        var plus_rides_content: Bool
    }
}

/// Where each space and the "+" sit in the bar (`ProfileBarLogic.strip`).
public nonisolated struct SpaceStrip: Sendable {
    /// One slot per space, in order: its leading x and width.
    public var slots: [(x: Double, width: Double)]
    /// The "+" slot, right after the last space's (on the bar's trailing edge for a scrolled strip).
    public var plus: (x: Double, width: Double)
    /// The spaces are too many for full slots: the inactive ones draw as
    /// small dots and the active one keeps its full mark.
    public var compact: Bool
    /// The dots do not fit even compact: the row scrolls to keep the active one in view.
    public var scrolled = false

    /// The strip's horizontal middle (the dots only, not the "+").
    public var midX: Double? {
        guard let first = slots.first, let last = slots.last else { return nil }
        return (first.x + last.x + last.width) / 2
    }
}

/// Recognizes one two-finger horizontal swipe over the sidebar: a
/// trackpad gesture whose horizontal travel passes `threshold` and clearly
/// dominates vertical travel switches the profile once per gesture.
public nonisolated struct ProfileSwipeTracker: Sendable {
    public enum Phase: String, Sendable { case began, changed, ended, momentum }

    public var threshold: Double
    /// A swipe's travel so far (`sidebar_row_content::profile_bar::Swipe`).
    private struct SwipeWire: Codable, Sendable { var dx = 0.0, dy = 0.0, fired = false, active = false }

    private var swipe = SwipeWire()

    public init(threshold: Double = 60) { self.threshold = threshold }

    /// Whether the gesture so far is horizontal (the sidebar should not
    /// scroll vertically for it).
    public private(set) var isHorizontal = false

    /// Whether the gesture so far can no longer turn horizontal: it moved past the decision travel at least as
    /// much up or down as sideways (`Swipe::DECIDE`). Once it has moved that far, one of this and `isHorizontal` holds.
    public private(set) var isVertical = false

    private static let decideTravel = 6.0

    /// Feeds one scroll event. Returns -1 (previous) or +1 (next) once per
    /// gesture when it qualifies. Positive `deltaX` is a swipe to the right
    /// (content moves right), which goes to the previous profile. Mirrors
    /// `sidebar_row_content::profile_bar::Swipe` inline to avoid JSON/FFI per 120Hz wheel event.
    public mutating func feed(deltaX: Double, deltaY: Double, phase: Phase) -> Int? {
        switch phase {
        case .began:
            swipe = SwipeWire(dx: deltaX, dy: deltaY, fired: false, active: true)
        case .changed:
            guard swipe.active else {
                isHorizontal = false
                isVertical = false
                return nil
            }
            swipe.dx += deltaX
            swipe.dy += deltaY
        case .ended, .momentum:
            swipe.active = false
            isHorizontal = false
            isVertical = false
            return nil
        }
        let absX = abs(swipe.dx), absY = abs(swipe.dy)
        isHorizontal = swipe.active && absX > absY && absX > Self.decideTravel
        isVertical = swipe.active && absY >= absX && absY > Self.decideTravel
        guard !swipe.fired, absX >= threshold, absX > absY * 2.0 else { return nil }
        swipe.fired = true
        return swipe.dx > 0 ? -1 : 1
    }
}
