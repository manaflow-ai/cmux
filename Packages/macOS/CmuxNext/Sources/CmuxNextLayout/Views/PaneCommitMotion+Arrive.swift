import AppKit
import CmuxNextDesign

/// Where a pane that an act brings starts its move, and the spring that a split's panes take when a camera moves
/// in the same pass (``panesPlaced(on:)``).
extension PaneCommitMotion {
    /// Where a pane that comes into `rect` starts: always with no room on one edge of `rect`, so every pane that
    /// comes grows in and none pops.
    /// - A pane that took its room from a pane (of `staying` that got smaller, the one that had the most of `rect`)
    ///   starts on the edge of `rect` that is away from that pane. The edge between the two then goes with that pane's edge.
    /// - A pane that took no pane's room (a new column at the strip's end, a new row under a column's rows that
    ///   overflow) starts on the edge of `rect` that it shares with the pane beside it, and grows away from it.
    /// - A pane with no pane beside it grows from its leading edge.
    static func start(of rect: CGRect, among staying: [Change]) -> CGRect {
        var giver: Change?
        var most: CGFloat = 0
        // Only a pane that got smaller gave room. A camera that moves in the same pass shifts every pane, so a pane that
        // only moved can overlap `rect` with its old frame (a new row under the last row: the row above, before the
        // reveal) without giving it any room.
        for change in staying where change.new.width < change.old.width - 0.5 || change.new.height < change.old.height - 0.5 {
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

    /// The move of each divider line of `screen` from where it showed before the act (`frames`), or, for a new line,
    /// from the edge of the pane that comes beside it.
    static func lines(on screen: ScreenContentView, from frames: [ObjectIdentifier: CGRect], changes: [Change]) -> [(CALayer, CGPoint, CGSize)] {
        screen.dividerViews.values.compactMap { view in
            guard !view.isHidden, let layer = view.layer else { return nil }
            let new = layer.frame
            guard let old = frames[ObjectIdentifier(view)] else {
                return changes.lazy.compactMap { Self.edge(of: $0, at: new) }.first.map { (layer, $0, .zero) }
            }
            return old == new ? nil : (layer, CGPoint(x: old.minX - new.minX, y: old.minY - new.minY), CGSize(width: old.width - new.width, height: old.height - new.height))
        }
    }

    /// Every layer move of an act on one spring: each pane's, its ring's and its clip's, the ground beside it, and the
    /// lines'. `unzooms`: the host whose clip shows an unzoom's last frame.
    func layerMoves(_ changes: [Change], lines: [(CALayer, CGPoint, CGSize)], unzooms: PaneHostView?) -> @MainActor (MotionSpring) -> Void {
        { [weak self] spring in
            guard let self else { return }
            for change in changes {
                guard let layer = change.host.layer else { continue }
                move(layer, spring, origin: change.origin, size: change.size)
                moveRing(of: change, spring)
                moveClip(of: change, spring, showsOldPicture: unzooms === change.host)
                // After the clip's move: a clip that moves takes the ground strips in, under its content.
                showGround(beside: change)
            }
            for (layer, origin, size) in lines { move(layer, spring, origin: origin, size: size) }
        }
    }

    /// `screen`'s change to `layout` only renames: the daemon's echo of a key's New Column or New Row gives the stand-in
    /// column or row the daemon's id, and every pane stays in its slot (``ScreenLayout/keepsPaneSlots(of:)``) at its
    /// size. Nothing moves, so a motion in flight goes on, and no act waits for a frame. A rename that also changes a
    /// size is a change of its own: the moves in flight are relative to the sizes before it.
    func renamesOnly(on screen: ScreenContentView, to layout: ScreenLayout, zoomed: Bool) -> Bool {
        guard screen.zoomed == zoomed, screen.layout != layout, screen.layout.keepsPaneSlots(of: layout) else { return false }
        let change = layout.sizeChange(from: screen.layout), same = change <= ScreenLayout.sameSize
        MotionTrace.note("layout.commit: ids renamed with each pane in its slot, sizes equal: \(same) (size change: \(change)), "
            + (same ? "the motion goes on (remaining: \(remaining))" : "a change of its own"))
        return same
    }

    /// A split's panes moved on their own spring: a camera that starts in a later pass of the same turn (the focus
    /// that goes to the new pane reveals it, after the pass that showed the split) still takes them onto its spring,
    /// until the turn's commit. No frame shows the first spring.
    func keepArrival(_ moves: @escaping @MainActor (MotionSpring) -> Void, on screen: ScreenContentView) {
        arrival = (serial: serial, moves: moves)
        let kept = serial
        screen.context.afterCommit { [weak self] in if self?.arrival?.serial == kept { self?.arrival = nil } }
    }

    /// A pass of `screen` with no change of its own: when a camera starts to move in the turn whose split's panes move
    /// on their own spring, those moves go onto the camera's spring, so the camera and the panes are one motion that
    /// lands in one frame (``panesPlaced(on:)``). The moves are replaced in this turn, before the commit.
    func retimeArrival(on screen: ScreenContentView) {
        guard let arrival, arrival.serial == serial, inFlight, Self.cameraMoves(on: screen) else { return }
        self.arrival = nil
        let prefix = "pane.commit.\(serial)."
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for entry in moved where entry.key.hasPrefix(prefix) { entry.layer.removeAnimation(forKey: entry.key) }
        moved.removeAll { $0.key.hasPrefix(prefix) }
        arrival.moves(.scroll)
        CATransaction.commit()
        let time = Motion.panes.spring(.scroll).settlingTime(within: Self.rest)
        remaining = max(remaining, time)
        MotionTrace.note("layout.commit: split moves on the camera's spring, which starts in its turn (spring: scroll, time: \(time))")
    }
}
