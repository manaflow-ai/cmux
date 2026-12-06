import AppKit
import QuartzCore

/// What is left of one act's move of a pane host's layer when a later act of the same motion starts: the layer's origin
/// starts `origin` from its place and its size `size` larger, on the spring and start of `template`, one of that act's
/// animations.
///
/// A mask that a later act puts on a pane under the others (`PaneCommitMotion+Under`) starts with no move, while the
/// pane that cuts its hole still goes on with the acts before. The pane under can still move with them too (a pane that
/// the later act took out), and its clip carries the mask. So the new hole gets, act by act, the moves of its pane less
/// the moves of the pane under, each on that act's spring and start: the hole is where its pane is at every point.
struct PaneEarlierMove {
    var origin: CGPoint
    var size: CGSize
    let template: CABasicAnimation

    /// The moves in flight on `layer` of each act but `current` (`pane.commit.<serial>`), by act: each act's additive
    /// `position` and `bounds.size` start values as a move of the layer's frame.
    static func moves(on layer: CALayer, besides current: String) -> [String: PaneEarlierMove] {
        var found: [String: (point: CGPoint, size: CGSize, template: CABasicAnimation)] = [:]
        for key in layer.animationKeys() ?? [] where key.hasPrefix("pane.commit.") {
            guard let animation = layer.animation(forKey: key) as? CABasicAnimation, animation.isAdditive, let path = animation.keyPath,
                  path == "position" || path == "bounds.size", key.hasSuffix("." + path), let value = animation.fromValue as? NSValue else { continue }
            let act = String(key.dropLast(path.count + 1))
            guard act != current else { continue }
            // The act's start in absolute time (0: its commit has not come yet, so a copy added now starts there too).
            let template = (animation.copy() as? CABasicAnimation) ?? animation
            if template.beginTime != 0 { template.beginTime = layer.convertTime(template.beginTime, to: nil) }
            var entry = found[act] ?? (point: .zero, size: .zero, template: template)
            if path == "position" { entry.point = value.pointValue } else { entry.size = value.sizeValue }
            found[act] = entry
        }
        let anchor = layer.anchorPoint
        return found.mapValues { entry in
            PaneEarlierMove(origin: CGPoint(x: entry.point.x - anchor.x * entry.size.width, y: entry.point.y - anchor.y * entry.size.height),
                            size: entry.size, template: entry.template)
        }
    }

    /// The moves of a hole, act by act: the moves `over` of the pane that cuts it, less the moves `under` of the pane
    /// whose clip carries the mask. An act with no move left is not in the result.
    static func hole(of over: [String: PaneEarlierMove], less under: [String: PaneEarlierMove]) -> [String: PaneEarlierMove] {
        var moves = over
        for (act, move) in under {
            var hole = moves[act] ?? PaneEarlierMove(origin: .zero, size: .zero, template: move.template)
            hole.origin.x -= move.origin.x
            hole.origin.y -= move.origin.y
            moves[act] = hole
        }
        return moves.filter { $0.value.origin != .zero || $0.value.size != .zero }
    }

    /// Every place of `rect` in `moves`. Each move starts its offset away and ends at none, on a spring that does not
    /// pass its end (a layout spring's damping fraction is 1 or more), so each edge stays between its place and its
    /// place plus the offsets on its side.
    static func reach(of rect: CGRect, _ moves: some Sequence<PaneEarlierMove>) -> CGRect {
        var low = CGPoint(x: rect.minX, y: rect.minY), high = CGPoint(x: rect.maxX, y: rect.maxY)
        for move in moves {
            low.x += min(0, move.origin.x)
            low.y += min(0, move.origin.y)
            high.x += max(0, move.origin.x + move.size.width)
            high.y += max(0, move.origin.y + move.size.height)
        }
        return CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y)
    }

    /// Puts the hole moves `moves` (by act, ``hole(of:less:)``) on the parts of `mask`, each on its act's spring and
    /// start. Returns each animation it added, for the motion's end to take away.
    static func add(_ moves: [String: PaneEarlierMove], toHoleOf mask: PaneHoleMaskLayer) -> [(layer: CALayer, key: String)] {
        var added: [(layer: CALayer, key: String)] = []
        for (act, move) in moves {
            mask.moveHole(by: move.origin, size: move.size) { part, origin, size in
                added += move.add(onto: part, act: act, origin: origin, size: size)
            }
        }
        return added
    }

    /// Puts a move of `part` on this move's spring and start, keyed as act `act`'s: the part starts `origin` from its
    /// place and `size` larger, and goes there in step with that act's panes. Returns each animation it added.
    func add(onto part: CALayer, act: String, origin: CGPoint, size: CGSize) -> [(layer: CALayer, key: String)] {
        let anchor = part.anchorPoint
        let point = CGPoint(x: origin.x + anchor.x * size.width, y: origin.y + anchor.y * size.height)
        let values: [(path: String, from: NSValue, to: NSValue, moves: Bool)] = [
            ("position", NSValue(point: point), NSValue(point: .zero), point != .zero),
            ("bounds.size", NSValue(size: size), NSValue(size: .zero), size != .zero),
        ]
        var added: [(layer: CALayer, key: String)] = []
        for value in values where value.moves {
            guard let animation = template.copy() as? CABasicAnimation else { continue }
            if animation.beginTime != 0 { animation.beginTime = part.convertTime(animation.beginTime, from: nil) }
            animation.keyPath = value.path
            animation.fromValue = value.from
            animation.toValue = value.to
            animation.isAdditive = true
            let key = "\(act).\(value.path)"
            part.add(animation, forKey: key)
            added.append((layer: part, key: key))
        }
        return added
    }
}
