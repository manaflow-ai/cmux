import AppKit
import CmuxNextDesign

/// Where a pane that a split brings starts its move when its neighbours gave it their room, which panes of a close
/// stay at their place, and what a probe reads of a camera in the pass that shows an act (``cameraMoves(on:)``).
extension PaneCommitMotion {
    /// Where a pane that comes into `rect` starts when a neighbour gave it room on an axis (``seam(of:among:across:)``):
    /// with no room on that axis, at the old seam between its two neighbours there, or at the old edge of its one
    /// neighbour there, kept inside `rect`. Each of its edges then goes on the act's spring from that seam to its place,
    /// as the neighbour on that side goes from its old rect to its new one. With two neighbours that were side by side
    /// before the act and that no act before still moves, the new pane is at no point of the move over either one, nor
    /// farther from it than at rest, also when one of them grows (an even split of the wider of two panes). With one
    /// neighbour that holds when that neighbour's old edge lies inside `rect`. Nil: no neighbour gave it room
    /// (``start(of:among:)`` decides). Nothing here depends on the order of `staying`.
    static func seamStart(of rect: CGRect, among staying: [Change]) -> CGRect? {
        seam(of: rect, among: staying, across: true) ?? seam(of: rect, among: staying, across: false)
    }

    /// `rect` with no room at the old seam of its neighbours `across` (left and right) or along (above and below), when
    /// one of them gave room on that axis: it got smaller there and its edge that faces `rect` moved away from `rect`
    /// (one that got smaller on its far side gave none). Nil: no neighbour on that axis gave room. With a neighbour on
    /// each side the seam is halfway between their old facing edges, wherever those are: a neighbour that grows has its
    /// old edge past `rect`, and the new pane's edge goes from there with it. With one, the seam is that neighbour's old
    /// edge, kept inside `rect`.
    private static func seam(of rect: CGRect, among staying: [Change], across: Bool) -> CGRect? {
        let (lead, trail) = across ? (Side.leading, Side.trailing) : (Side.top, Side.bottom)
        let before = neighbour(of: rect, on: lead, among: staying), after = neighbour(of: rect, on: trail, among: staying)
        func size(_ frame: CGRect) -> CGFloat { across ? frame.width : frame.height }
        func high(_ frame: CGRect) -> CGFloat { across ? frame.maxX : frame.maxY }
        func low(_ frame: CGRect) -> CGFloat { across ? frame.minX : frame.minY }
        let leadGave = before.map { size($0.new) < size($0.old) - 0.5 && high($0.new) < high($0.old) - 0.5 } == true
        let trailGave = after.map { size($0.new) < size($0.old) - 0.5 && low($0.new) > low($0.old) + 0.5 } == true
        guard leadGave || trailGave else { return nil }
        let near = before.map { high($0.old) }, far = after.map { low($0.old) }
        let at: CGFloat
        if let near, let far {
            at = (near + far) / 2
        } else if let edge = near ?? far {
            at = min(max(edge, low(rect)), high(rect))
        } else {
            return nil
        }
        return across ? CGRect(x: at, y: rect.minY, width: 0, height: rect.height) : CGRect(x: rect.minX, y: at, width: rect.width, height: 0)
    }

    /// The pane of `staying` nearest to `rect` on `side` by its place after the act; at one distance the one that is
    /// beside more of `rect`, then the first pane id.
    private static func neighbour(of rect: CGRect, on side: Side, among staying: [Change]) -> Change? {
        func span(_ frame: CGRect) -> CGFloat {
            side == .leading || side == .trailing ? min(frame.maxY, rect.maxY) - max(frame.minY, rect.minY)
                : min(frame.maxX, rect.maxX) - max(frame.minX, rect.minX)
        }
        return staying.filter { Side(of: $0.new, from: rect) == side }.min {
            (side.gap(from: $0.new, to: rect), -span($0.new), $0.host.pane.rawValue) < (side.gap(from: $1.new, to: rect), -span($1.new), $1.host.pane.rawValue)
        }
    }

    /// A side of a pane's rect that another pane is on, in the order that breaks a tie between two neighbours.
    private enum Side: Int {
        case leading, top, trailing, bottom

        /// The side of `rect` that `other` is on: past that edge (within one point) and beside it on the other axis.
        /// Nil: `other` overlaps `rect`, or touches it only at a corner.
        init?(of other: CGRect, from rect: CGRect) {
            let besideY = min(other.maxY, rect.maxY) - max(other.minY, rect.minY) > 1
            let besideX = min(other.maxX, rect.maxX) - max(other.minX, rect.minX) > 1
            if besideY, other.maxX <= rect.minX + 1 { self = .leading }
            else if besideX, other.maxY <= rect.minY + 1 { self = .top }
            else if besideY, other.minX >= rect.maxX - 1 { self = .trailing }
            else if besideX, other.minY >= rect.maxY - 1 { self = .bottom }
            else { return nil }
        }

        /// How far `other`, on this side, is from `rect`.
        func gap(from other: CGRect, to rect: CGRect) -> CGFloat {
            switch self {
            case .leading: rect.minX - other.maxX
            case .top: rect.minY - other.maxY
            case .trailing: other.minX - rect.maxX
            case .bottom: other.minY - rect.maxY
            }
        }
    }

    /// The panes of a close whose content does not ride (a page drawn in its own window) and that only grow where they
    /// are, each at its new rect: they show there from the frame that shows the close, with no move. The room each
    /// takes was the closed pane's, which stays under it to the motion's end, cut where the pane is (`cut`): no hole
    /// opens. The other panes still move; before, one such pane showed the whole close in one frame.
    ///
    /// When another pane showed before the close in a part of such a pane's new rect (even sizing moves that pane
    /// too), that pane would move under a pane that already shows at its new size: two pictures at one place. Then no
    /// pane stays at its place (empty), and the close shows in one frame.
    static func stayed(among staying: [Change], at act: Act) -> [Change] {
        guard act == .close else { return [] }
        let growers = staying.filter { $0.old != $0.new && !$0.host.content.paneRidesCommitMotion && $0.new.contains($0.old) }
        for grower in growers {
            for other in staying where other.host !== grower.host {
                let shared = other.old.intersection(grower.new)
                if !shared.isNull, shared.width > 1, shared.height > 1 { return [] }
            }
        }
        return growers.map { Change(host: $0.host, old: $0.new, new: $0.new) }
    }

    /// A camera of `screen` moves in this pass: the strip's (a new column revealed past the screen's edge) or a row
    /// column's (a new row revealed under rows that overflow). A user's scroll gesture owns the strip's camera.
    static func cameraMoves(on screen: ScreenContentView) -> Bool {
        (!screen.isUserScrolling && screen.scroll.value != screen.scroll.target) || screen.rowsMoving
    }
}
