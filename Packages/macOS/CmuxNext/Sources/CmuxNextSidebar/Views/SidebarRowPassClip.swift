import AppKit
import CmuxNextDesign
import QuartzCore

// ROWS PASSED IN A SEE-THROUGH WINDOW: a row that changes its place in the list passes over the rows between its old
// slot and its new one (`RowMotion.passOver`, `SidebarRowCrossings`). On an opaque window it carries the sidebar's own
// ground and covers them. A see-through window (translucent, frosted, glass, a picture) has no color to carry, so
// there the rows hid for the move: the rows the selected row crossed, or the row that moved itself, which faded in at
// its slot once the move had nearly settled. That left a slot laid out with no row in it, and a selected row dropped
// far from its place flew over a list with every row between not drawn.
//
// Nothing hides now. The row that passes draws whole, above the others, and each row under it is clipped to the part
// the passing row is not over: a mask on the row whose clear band follows the passing row. The band is read from the
// springs the move put on both rows (`SidebarDragSpring`: additive, on the render server), sampled over the move and
// played back there as one keyframe animation from the same instant, so no title shows through another and no main
// thread frame drives it. A second change while a row is still on its way reads the springs again.

/// The clips one move of the list gives the rows under the rows that pass over them.
@MainActor
struct SidebarRowPassClip {
    /// The rows that pass over others: this move's, and the ones still on their way from the move before.
    var passing: [SidebarRowView]
    /// The rows this move shows that were in the list before it.
    var rows: [SidebarRowView]

    static let name = "cmux.passClip"
    private static let animationKey = "cmux.passClip.path"
    /// Samples a second of the move, and the most of them (a spring far longer than any the list runs).
    private static let rate: Double = 120
    private static let most = 360
    /// How far past the row's own bounds its mask reaches: what a row draws outside them stays drawn, and a mask
    /// left on a row that grew clips none of it.
    private static let reach: CGFloat = 1000

    /// Clips every row under a passing row for the length of the move, and takes the clip of an earlier move off
    /// the rows no row passes now. Called once the move's springs are on the rows: the clips are read from them.
    func run(in list: SidebarListView) {
        let now = CACurrentMediaTime()
        guard !passing.isEmpty else { return Self.clear(in: list) }
        var stack: [ObjectIdentifier: Int] = [:]
        for (place, view) in list.subviews.enumerated() { stack[ObjectIdentifier(view)] = place }
        var tops: [(view: SidebarRowView, track: Track, place: Int)] = []
        for view in passing {
            guard let layer = view.layer, let place = stack[ObjectIdentifier(view)] else { continue }
            let track = Track(layer, at: now)
            view.passesOverUntil = track.end > now ? track.end : nil
            if track.end > now { tops.append((view, track, place)) }
        }
        let end = tops.map(\.track.end).max() ?? now
        let count = min(Self.most, Int(((end - now) * Self.rate).rounded(.up))) + 1
        guard count > 1 else { return Self.clear(in: list) }
        let times = (0..<count).map { now + Double($0) / Self.rate }
        // Where each passing row is drawn at each sample: its y span in the list's layer.
        let bands = tops.map { top in
            times.map { time -> (CGFloat, CGFloat) in
                let carried = top.track.offset(at: time)
                return (top.track.minY + carried, top.track.maxY + carried)
            }
        }
        for row in rows {
            guard let layer = row.layer, layer.mask == nil || layer.mask?.name == Self.name else { continue } // a fold's clip stands
            let place = stack[ObjectIdentifier(row)] ?? -1
            let above = tops.indices.filter { tops[$0].place > place }
            guard !above.isEmpty, !row.isHidden, let paths = Self.paths(for: layer, under: above.map { bands[$0] }, at: times) else {
                row.clearPassClip(keepingPass: true)
                continue
            }
            Self.clip(layer, to: paths, from: now)
        }
    }

    /// Takes every pass clip off the list's rows: the move ended, or a change without motion put the rows in place.
    static func clear(in list: SidebarListView) {
        for view in list.rowViews.values { view.clearPassClip() }
    }

    /// One row's drawn place over the move: its layer's frame in the list's layer, and what its springs still carry.
    private struct Track {
        var minY: CGFloat
        var maxY: CGFloat
        var springs: [(from: CGFloat, begin: CFTimeInterval, spring: CASpringAnimation)] = []
        /// When the last of the springs ends (media time).
        var end: CFTimeInterval

        init(_ layer: CALayer, at now: CFTimeInterval) {
            let frame = layer.frame
            minY = frame.minY
            maxY = frame.maxY
            end = now
            let shift = layer.convertTime(now, from: nil) - now
            for key in layer.animationKeys() ?? [] {
                guard let spring = layer.animation(forKey: key) as? CASpringAnimation, spring.isAdditive, spring.keyPath == "position",
                      let from = (spring.fromValue as? NSValue)?.pointValue else { continue }
                let begin = spring.beginTime - shift
                springs.append((from.y, begin, spring))
                end = max(end, begin + spring.duration)
            }
        }

        /// How far from its frame the layer is drawn at media time `time`. A spring not begun yet holds its start.
        func offset(at time: CFTimeInterval) -> CGFloat {
            var carried: CGFloat = 0
            for (from, begin, spring) in springs where time - begin < spring.duration {
                carried += from * (1 - MotionPath.springProgress(spring, at: time - begin))
            }
            return carried
        }
    }

    /// The part of `layer` drawn at each sample, as a path in its own coordinates: its bounds (and `reach` around
    /// them) less the band of every row passing over it (`bands`, one list of spans a passing row, in the layer
    /// above's coordinates). Every path holds the same count of rectangles, each one's edges moving without a jump
    /// from sample to sample, so the animation between two samples is the drawn part too. Nil when no band reaches
    /// the layer at any sample.
    private static func paths(for layer: CALayer, under bands: [[(CGFloat, CGFloat)]], at times: [CFTimeInterval]) -> [CGPath]? {
        guard let above = layer.superlayer else { return nil }
        let track = Track(layer, at: times[0])
        // The layer's own y for a y of the layer above, with the layer at its frame (either may run up or down).
        let origin = layer.convert(CGPoint(x: 0, y: track.minY), from: above).y
        let slope = layer.convert(CGPoint(x: 0, y: track.minY + 1), from: above).y - origin
        let bounds = layer.bounds
        let low = bounds.minY - reach, high = bounds.maxY + reach
        var touched = false
        var paths: [CGPath] = []
        paths.reserveCapacity(times.count)
        for (sample, time) in times.enumerated() {
            let carried = track.offset(at: time)
            let holes = bands.map { band -> (CGFloat, CGFloat) in
                let first = origin + slope * (band[sample].0 - carried - track.minY)
                let second = origin + slope * (band[sample].1 - carried - track.minY)
                return (min(first, second), max(first, second))
            }.sorted { $0.0 < $1.0 }
            let path = CGMutablePath()
            var edge = low
            for hole in holes + [(high, high)] {
                if hole.0 < bounds.maxY, hole.1 > bounds.minY { touched = true }
                let top = min(max(edge, low), high)
                let bottom = max(top, min(max(hole.0, low), high))
                path.addRect(CGRect(x: bounds.minX - reach, y: top, width: bounds.width + 2 * reach, height: bottom - top))
                edge = max(edge, hole.1)
            }
            paths.append(path)
        }
        return touched ? paths : nil
    }

    /// Masks `layer` to `paths`, one a sample from media time `now`; after the last the whole layer shows.
    private static func clip(_ layer: CALayer, to paths: [CGPath], from now: CFTimeInterval) {
        let bounds = layer.bounds
        let mask = (layer.mask as? CAShapeLayer) ?? CAShapeLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.name = name
        // The mask's coordinates are the layer's own; its fill is a shape layer's own (opaque).
        mask.bounds = bounds
        mask.position = CGPoint(x: bounds.midX, y: bounds.midY)
        mask.path = CGPath(rect: bounds.insetBy(dx: -reach, dy: -reach), transform: nil)
        if layer.mask !== mask { layer.mask = mask }
        CATransaction.commit()
        guard paths.count > 1 else { return mask.removeAnimation(forKey: animationKey) }
        // The move's curve is in the samples already (the springs read above), so the gate adds no timing of its own.
        let follow = Motion.sampledKeyframes("path", values: paths, duration: Double(paths.count - 1) / rate)
        follow.beginTime = layer.convertTime(now, from: nil)
        follow.fillMode = .backwards
        mask.add(follow, forKey: animationKey)
    }
}

extension SidebarRowView {
    /// Takes a pass clip off the row (`SidebarRowPassClip`): its move ended, the rows were put in place without
    /// motion, or the view leaves its row. `keepingPass`: the row itself may still pass over others.
    func clearPassClip(keepingPass: Bool = false) {
        if !keepingPass { passesOverUntil = nil }
        guard let layer, layer.mask?.name == SidebarRowPassClip.name else { return }
        layer.mask = nil
    }
}
