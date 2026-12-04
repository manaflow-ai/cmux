import AppKit
import CmuxNextDesign

/// Where a pane that an act brings starts its move, and the spring that a split's panes take when a camera moves
/// in the same pass (``panesPlaced(on:)``).
extension PaneCommitMotion {
    /// Where a pane that comes into `rect` starts: always with no room in `rect`, so every pane that comes grows in and
    /// none pops. Nothing here depends on the order of `staying`.
    /// - A pane that took room from its neighbours (one of them got smaller on an axis) starts at the old seam between
    ///   its two neighbours on that axis, or at the old far edge of its one neighbour there. Each of its edges then
    ///   goes with the edge of the neighbour on that side: no gap and no overlap at any point of the move.
    /// - A pane that took no pane's room (a new column at the strip's end, a new row under a column's rows that
    ///   overflow) starts on the edge of `rect` that it shares with the pane beside it, and grows away from it. A
    ///   camera that moves in the same pass shifts every pane, so a pane that only moved gives no seam.
    /// - A pane with no pane beside it grows from its leading edge.
    static func start(of rect: CGRect, among staying: [Change]) -> CGRect {
        if let seam = seam(of: rect, among: staying, across: true) ?? seam(of: rect, among: staying, across: false) { return seam }
        // The nearest pane on a side, by its place after the act; at one distance the leading side, then the top.
        let beside = staying.compactMap { change in Side(of: change.new, from: rect).map { (side: $0, gap: $0.gap(from: change.new, to: rect)) } }
            .min { ($0.gap, $0.side.rawValue) < ($1.gap, $1.side.rawValue) }
        return (beside?.side ?? .leading).edge(of: rect)
    }

    /// `rect` with no room at the old seam of its neighbours `across` (left and right) or along (above and below), when
    /// one of them got smaller on that axis. Nil: no neighbour on that axis gave room. A neighbour counts only when its
    /// old frame reached into `rect` on that axis: one that got smaller on its far side gave `rect` no room.
    private static func seam(of rect: CGRect, among staying: [Change], across: Bool) -> CGRect? {
        let (lead, trail) = across ? (Side.leading, Side.trailing) : (Side.top, Side.bottom)
        let before = neighbour(of: rect, on: lead, among: staying).flatMap { (across ? $0.old.maxX : $0.old.maxY) > (across ? rect.minX : rect.minY) + 0.5 ? $0 : nil }
        let after = neighbour(of: rect, on: trail, among: staying).flatMap { (across ? $0.old.minX : $0.old.minY) < (across ? rect.maxX : rect.maxY) - 0.5 ? $0 : nil }
        func size(_ frame: CGRect) -> CGFloat { across ? frame.width : frame.height }
        guard [before, after].contains(where: { $0.map { size($0.new) < size($0.old) - 0.5 } == true }) else { return nil }
        let near = before.map { across ? $0.old.maxX : $0.old.maxY }, far = after.map { across ? $0.old.minX : $0.old.minY }
        guard let at = near.map({ near in far.map { (near + $0) / 2 } ?? near }) ?? far else { return nil }
        return across ? CGRect(x: min(max(at, rect.minX), rect.maxX), y: rect.minY, width: 0, height: rect.height)
            : CGRect(x: rect.minX, y: min(max(at, rect.minY), rect.maxY), width: rect.width, height: 0)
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
    /// from the edge of the pane that comes beside it (that change is the line's last value).
    static func lines(on screen: ScreenContentView, from frames: [ObjectIdentifier: CGRect], changes: [Change]) -> [(CALayer, CGPoint, CGSize, Change?)] {
        screen.dividerViews.values.compactMap { view in
            guard !view.isHidden, let layer = view.layer else { return nil }
            let new = layer.frame
            guard let old = frames[ObjectIdentifier(view)] else {
                return changes.lazy.compactMap { change in Self.edge(of: change, at: new).map { (change, $0) } }.first.map { (layer, $0.1, CGSize.zero, Optional($0.0)) }
            }
            return old == new ? nil : (layer, CGPoint(x: old.minX - new.minX, y: old.minY - new.minY), CGSize(width: old.width - new.width, height: old.height - new.height), nil)
        }
    }

    /// Every layer move of an act on one spring: each pane's, its ring's and its clip's, the ground beside it, and the
    /// lines'. `unzooms`: the host whose clip shows an unzoom's last frame.
    func layerMoves(_ changes: [Change], lines: [(CALayer, CGPoint, CGSize, Change?)], unzooms: PaneHostView?) -> @MainActor (MotionSpring) -> Void {
        { [weak self] spring in
            guard let self else { return }
            for change in changes {
                guard let layer = change.host.layer else { continue }
                move(layer, spring, origin: change.origin, size: change.size)
                moveRing(of: change, spring)
                moveClip(of: change, spring, showsOldPicture: unzooms === change.host)
                followOnRingAndClip(of: change)
                // After the clip's move: a clip that moves takes the ground strips in, under its content.
                showGround(beside: change)
            }
            for (layer, origin, size, comes) in lines {
                move(layer, spring, origin: origin, size: size)
                if let comes { followOnNewLine(layer, of: comes) }
            }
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

/// A pane that comes beside a neighbour that still moves from an earlier act: the model frames say where that neighbour
/// rests, not where it shows. Each edge of the coming pane takes the in-flight move of the neighbour's edge that faces it,
/// so it shows on that edge in every frame, until that act's spring ends.
extension PaneCommitMotion {
    /// ``start(of:among:)`` for `host`, which comes into `rect`, with the moves still in flight on its neighbours put on
    /// its layer (``edgesInFlight(of:among:current:)``). In the act's pass before `cut`: a hole under a pane reads the
    /// moves on it when it is cut.
    func start(of host: PaneHostView, in rect: CGRect, among staying: [Change]) -> CGRect {
        if let layer = host.layer {
            for edges in Self.edgesInFlight(of: rect, among: staying, current: serial + 1) {
                follow(edges, on: layer, origin: edges.lead, size: edges.size)
            }
        }
        return Self.start(of: rect, among: staying)
    }

    /// The in-flight move of one earlier act on a coming pane's edges: how far its leading (left, top) and trailing
    /// (right, bottom) edges show from their places at that act's start, and one animation of that act, for its spring
    /// and its begin time on `layer`.
    struct InFlightEdges {
        /// The act's key prefix, `pane.commit.<serial>.`.
        var act: String
        var source: CASpringAnimation
        var layer: CALayer
        var lead = CGPoint.zero, trail = CGPoint.zero
        var size: CGSize { CGSize(width: trail.x - lead.x, height: trail.y - lead.y) }
    }

    /// Each earlier act whose moves are still on a neighbour of `rect`, with the move of the edge of each neighbour that
    /// faces `rect`: the neighbours before and after it give its x edges, the ones above and below its y edges. A move of
    /// a neighbour on the other axis is not on an edge that it shares with `rect`, and gives nothing; an axis with one
    /// neighbour moves that edge only, and the far edge rests. One act has one spring and one begin time, so the edges
    /// of two neighbours in one act add up; should two of them differ, only the first neighbour's edge (before, then
    /// above) is taken. Acts of different serials have keys of their own.
    static func edgesInFlight(of rect: CGRect, among staying: [Change], current: Int) -> [InFlightEdges] {
        var acts: [String: InFlightEdges] = [:]
        for side in [Side.leading, .top, .trailing, .bottom] {
            guard let layer = neighbour(of: rect, on: side, among: staying)?.host.layer else { continue }
            for (act, moves) in inFlight(on: layer, current: current) {
                var edges = acts[act] ?? InFlightEdges(act: act, source: moves.source, layer: layer)
                guard sameTiming(edges, moves.source, on: layer) else {
                    MotionTrace.note("layout.commit: \(act) moves two neighbours of a new pane on two springs; one edge rests")
                    continue
                }
                let anchor = layer.anchorPoint, p = moves.position, s = moves.size
                switch side {
                case .leading: edges.lead.x = p.x + (1 - anchor.x) * s.width
                case .top: edges.lead.y = p.y + (1 - anchor.y) * s.height
                case .trailing: edges.trail.x = p.x - anchor.x * s.width
                case .bottom: edges.trail.y = p.y - anchor.y * s.height
                }
                acts[act] = edges
            }
        }
        return acts.keys.sorted().compactMap { acts[$0] }
    }

    /// Whether `animation` on `layer` has the spring and the begin time of `edges`' act (within a millisecond: two acts
    /// are a frame apart).
    private static func sameTiming(_ edges: InFlightEdges, _ animation: CASpringAnimation, on layer: CALayer) -> Bool {
        let a = edges.source, begin = { (time: CFTimeInterval, on: CALayer) -> CFTimeInterval in time == 0 ? 0 : on.convertTime(time, to: nil) }
        return a.mass == animation.mass && a.stiffness == animation.stiffness && a.damping == animation.damping
            && a.initialVelocity == animation.initialVelocity && abs(begin(a.beginTime, edges.layer) - begin(animation.beginTime, layer)) < 0.001
    }

    /// The moves on `layer` of each act before act `current`, by its key prefix: the start values of its position and of
    /// its size, and one of its animations. A move's key is `pane.commit.<serial>.<key path>` (``add(_:from:to:on:_:)``).
    static func inFlight(on layer: CALayer, current: Int) -> [String: (position: CGPoint, size: CGSize, source: CASpringAnimation)] {
        var acts: [String: (position: CGPoint, size: CGSize, source: CASpringAnimation)] = [:]
        for key in layer.animationKeys() ?? [] where key.hasPrefix("pane.commit.") && !key.hasPrefix("pane.commit.\(current).") {
            guard let animation = layer.animation(forKey: key) as? CASpringAnimation, animation.isAdditive, let path = animation.keyPath,
                  path == "position" || path == "bounds.size", key.hasSuffix("." + path), let from = animation.fromValue as? NSValue else { continue }
            let act = String(key.dropLast(path.count))
            var moves = acts[act] ?? (position: .zero, size: .zero, source: animation)
            if path == "position" { moves.position = from.pointValue } else { moves.size = from.sizeValue }
            acts[act] = moves
        }
        return acts
    }

    /// Puts `edges` on `layer` of a coming pane: `origin` and `size` away from its place and size at that act's start,
    /// under that act's key, on its spring from its begin time. The act's moves on the neighbour and these end together,
    /// ``finish()`` takes both away, and a hole under the pane reads them as that act's move. A begin time of 0: the act
    /// is not committed yet, and the copy starts with it.
    func follow(_ edges: InFlightEdges, on layer: CALayer, origin: CGPoint, size: CGSize) {
        let anchor = layer.anchorPoint
        let point = CGPoint(x: origin.x + anchor.x * size.width, y: origin.y + anchor.y * size.height)
        let moves: [(String, NSValue, NSValue)] = [("position", NSValue(point: point), NSValue(point: .zero)), ("bounds.size", NSValue(size: size), NSValue(size: .zero))]
        for (path, from, to) in moves where path == "position" ? point != .zero : size != .zero {
            guard let animation = edges.source.copy() as? CASpringAnimation else { continue }
            animation.keyPath = path
            animation.fromValue = from
            animation.toValue = to
            animation.isAdditive = true
            if edges.source.beginTime != 0 {
                animation.beginTime = layer.convertTime(edges.layer.convertTime(edges.source.beginTime, to: nil), from: nil)
            }
            layer.add(animation, forKey: edges.act + path)
            moved.append((layer: layer, key: edges.act + path))
        }
    }

    /// A coming pane's ring and moving clip take the in-flight moves that its layer took (``start(of:in:among:)``), as
    /// they take its own move: the ring its origin and size, the ring's layers and the clip their size. Each of those
    /// layers that the moves together make narrower than nothing hides until it has room. After the clip's own move.
    /// The parts of the clip's rounded mask (``roundMovingClip(of:_:)``) take them as they take the clip's own move: else
    /// the content ends short of the drawn edge, or its rounded corners are past the clip's edge and show square.
    func followOnRingAndClip(of change: Change) {
        guard change.comes, let layer = change.host.layer else { return }
        let acts = Self.inFlight(on: layer, current: serial)
        guard !acts.isEmpty else { return }
        let ring = change.host.chrome.layer
        let clip = change.host.clipView.layer.flatMap { clip in moved.contains { $0.layer === clip } ? clip : nil }
        let parts = clip?.mask.flatMap { $0.name == Self.clipMaskName ? $0.sublayers : nil }.flatMap { $0.count == 4 ? $0 : nil }
        for act in acts.keys.sorted() {
            guard let moves = acts[act] else { continue }
            let edges = InFlightEdges(act: act, source: moves.source, layer: layer)
            let origin = CGPoint(x: moves.position.x - layer.anchorPoint.x * moves.size.width, y: moves.position.y - layer.anchorPoint.y * moves.size.height)
            if let ring { follow(edges, on: ring, origin: origin, size: moves.size) }
            for each in (ring?.sublayers ?? []) + (clip.map { [$0] } ?? []) { follow(edges, on: each, origin: .zero, size: moves.size) }
            guard let parts else { continue }
            let size = moves.size
            follow(edges, on: parts[0], origin: .zero, size: size)
            follow(edges, on: parts[1], origin: .zero, size: CGSize(width: size.width, height: 0))
            follow(edges, on: parts[2], origin: CGPoint(x: 0, y: size.height), size: CGSize(width: size.width, height: 0))
            follow(edges, on: parts[3], origin: .zero, size: CGSize(width: 0, height: size.height))
        }
        let shapes = (ring.map { [$0] + ($0.sublayers ?? []) } ?? []) + (clip.map { [$0] } ?? []) + (parts.map { [$0[0]] } ?? [])
        for each in [layer] + shapes { hideWhileNarrowerThanNothing(each) }
    }

    /// A new divider line on an edge of `change`'s coming pane takes that edge's in-flight moves, as it takes the pane's
    /// own move (``lines(on:from:changes:)``): it shows on the pane's drawn edge, not on its place at rest. A line that
    /// was there keeps the moves that it had.
    func followOnNewLine(_ line: CALayer, of change: Change) {
        guard let host = change.host.layer else { return }
        let frame = line.frame, new = change.new, across = frame.height >= frame.width, anchor = host.anchorPoint
        let leading = across ? abs(frame.midX - new.minX) <= abs(frame.midX - new.maxX) : abs(frame.midY - new.minY) <= abs(frame.midY - new.maxY)
        for act in Self.inFlight(on: host, current: serial).sorted(by: { $0.key < $1.key }) {
            let (p, s) = (act.value.position, act.value.size)
            let shift = across ? p.x - anchor.x * s.width + (leading ? 0 : s.width) : p.y - anchor.y * s.height + (leading ? 0 : s.height)
            follow(InFlightEdges(act: act.key, source: act.value.source, layer: host), on: line,
                   origin: across ? CGPoint(x: shift, y: 0) : CGPoint(x: 0, y: shift), size: .zero)
        }
    }

    /// Hides `layer` while the size moves on it (this act's and the in-flight ones that it took) together make it narrower
    /// than nothing: a frame with a size below zero is no frame. The moves of two acts have two springs and two begin
    /// times, and their sum has no closed form for its zero: the last time on a 240 Hz grid at which the layer is
    /// narrower than nothing, then the time after it at which it has room, to a tenth of a millisecond.
    func hideWhileNarrowerThanNothing(_ layer: CALayer) {
        let now = layer.convertTime(CACurrentMediaTime(), from: nil), rest = layer.bounds.size
        let sizes = (layer.animationKeys() ?? []).compactMap { key -> (spring: CASpringAnimation, from: CGSize, past: Double)? in
            guard key.hasPrefix("pane.commit."), key.hasSuffix(".bounds.size"), let spring = layer.animation(forKey: key) as? CASpringAnimation,
                  spring.isAdditive, let from = spring.fromValue as? NSValue else { return nil }
            return (spring, from.sizeValue, spring.beginTime == 0 ? 0 : now - spring.beginTime)
        }
        let end = sizes.map { $0.spring.duration - $0.past }.max() ?? 0
        func narrower(at t: Double) -> Bool {
            let shown = sizes.reduce(rest) { size, move in
                let left = Self.left(of: move.spring, at: t + move.past)
                return CGSize(width: size.width + move.from.width * left, height: size.height + move.from.height * left)
            }
            return shown.width < -0.5 || shown.height < -0.5
        }
        guard end > 0, var low = stride(from: 0, through: end, by: 1.0 / 240).filter(narrower).last else { return }
        var hidden = min(end, low + 1.0 / 240)
        while hidden - low > 0.0001 {
            let mid = (low + hidden) / 2
            if narrower(at: mid) { low = mid } else { hidden = mid }
        }
        let gate = CAKeyframeAnimation(keyPath: "opacity")
        gate.calculationMode = .discrete
        gate.isAdditive = true
        gate.values = [NSNumber(value: Float(-1)), NSNumber(value: Float(0))]
        gate.keyTimes = [0, NSNumber(value: hidden / end), 1]
        gate.duration = end
        let key = "pane.commit.\(serial).follow"
        layer.add(gate, forKey: key)
        moved.append((layer: layer, key: key))
    }

    /// The part of its way (from 1 to 0) that `spring` has left `t` seconds after its begin; 0 from its
    /// duration on, when Core Animation takes it away.
    static func left(of spring: CASpringAnimation, at t: Double) -> Double {
        guard t > 0 else { return 1 }
        guard t < spring.duration else { return 0 }
        let w = (spring.stiffness / spring.mass).squareRoot(), z = spring.damping / (2 * (spring.stiffness * spring.mass).squareRoot())
        let v = spring.initialVelocity
        if abs(z - 1) < 1e-3 { return (1 + (w - v) * t) * exp(-w * t) }
        if z > 1 {
            let s = w * (z * z - 1).squareRoot(), fast = -z * w - s, slow = -z * w + s, part = (-v - fast) / (slow - fast)
            return part * exp(slow * t) + (1 - part) * exp(fast * t)
        }
        let d = w * (1 - z * z).squareRoot()
        return exp(-z * w * t) * (cos(d * t) + (z * w - v) / d * sin(d * t))
    }
}
