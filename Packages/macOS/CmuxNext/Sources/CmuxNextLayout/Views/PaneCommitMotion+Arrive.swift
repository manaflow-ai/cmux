import AppKit
import CmuxNextDesign

/// Where a pane that an act brings starts its move, and the spring that a split's panes take when a camera moves
/// in the same pass (``panesPlaced(on:)``).
extension PaneCommitMotion {
    /// Where a pane that comes into `rect` starts: always with no room on one edge of `rect`, so every pane that
    /// comes grows in and none pops.
    /// - A pane that took its room from a pane (the one of `staying` that had the most of `rect`) starts on the edge
    ///   of `rect` that is away from that pane. The edge between the two then goes with that pane's edge.
    /// - A pane that took no pane's room (a new column at the strip's end, a new row under a column's rows that
    ///   overflow) starts on the edge of `rect` that it shares with the pane beside it, and grows away from it.
    /// - A pane with no pane beside it grows from its leading edge.
    static func start(of rect: CGRect, among staying: [Change]) -> CGRect {
        var giver: Change?
        var most: CGFloat = 0
        for change in staying {
            let shared = change.old.intersection(rect)
            let area = shared.isNull ? 0 : shared.width * shared.height
            if area > most { (giver, most) = (change, area) }
        }
        if let now = giver?.new {
            if now.maxX <= rect.minX + 1 { return Side.trailing.edge(of: rect) }
            if now.minX >= rect.maxX - 1 { return Side.leading.edge(of: rect) }
            if now.maxY <= rect.minY + 1 { return Side.bottom.edge(of: rect) }
            if now.minY >= rect.maxY - 1 { return Side.top.edge(of: rect) }
        }
        // The nearest pane on a side, by its place after the act; at one distance the leading side, then the top.
        let beside = staying.compactMap { change in Side(of: change.new, from: rect).map { (side: $0, gap: $0.gap(from: change.new, to: rect)) } }
            .min { ($0.gap, $0.side.rawValue) < ($1.gap, $1.side.rawValue) }
        return (beside?.side ?? .leading).edge(of: rect)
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

        /// `rect` with no room, on this edge.
        func edge(of rect: CGRect) -> CGRect {
            switch self {
            case .leading: CGRect(x: rect.minX, y: rect.minY, width: 0, height: rect.height)
            case .top: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 0)
            case .trailing: CGRect(x: rect.maxX, y: rect.minY, width: 0, height: rect.height)
            case .bottom: CGRect(x: rect.minX, y: rect.maxY, width: rect.width, height: 0)
            }
        }
    }

    /// A camera of `screen` moves in this pass: the strip's (a new column revealed past the screen's edge) or a row
    /// column's (a new row revealed under rows that overflow). A user's scroll gesture owns the strip's camera.
    static func cameraMoves(on screen: ScreenContentView) -> Bool {
        (!screen.isUserScrolling && screen.scroll.value != screen.scroll.target) || screen.rowsMoving
    }
}
