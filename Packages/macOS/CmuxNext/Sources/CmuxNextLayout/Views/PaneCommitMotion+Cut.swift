import AppKit
import CmuxNextDesign

/// The holes in the panes that lie under other panes while panes move: a pane under others shows only where no pane
/// above it is, so each point of the screen shows at most one pane's content, also in a see-through window, where a
/// pane above hides nothing under it.
///
/// A pane under others has one ``PaneHoleMaskLayer`` for each pane above it that meets it in the move, each the mask
/// of the one before: the clip shows where every mask is opaque, the complement of the union of the holes. A hole is
/// its pane's rect less the place of the pane under it, in every frame: it gets the moves that its pane has in flight
/// (this act's, and what is left of an act before, each on that act's own spring and start), less the moves of the
/// pane under it. A pane at its place has a hole at that place from the first frame. All of it runs on the render
/// server. A clip that a mask rounds while it moves (`PaneCommitMotion+ClipMask`) keeps that mask first, and the holes
/// hang under it. ``finish()`` takes every hole away (``uncutAll()``).
extension PaneCommitMotion {
    /// One move of a pane: how far its origin starts from its place and how much larger it starts. `template`: the
    /// animation of an act before whose spring and start the move has; nil: this act's move, on its spring.
    struct Shift {
        var origin: CGPoint = .zero
        var size: CGSize = .zero
        var template: CABasicAnimation?
    }

    /// Each pane in `under`, and, with `still`, each pane that an act before kept under the others and that still shows,
    /// shows only outside the panes above it until the motion's end: the pane of each change of `movers`; with `still`,
    /// each other shown pane that is not under (a pane at its place, or one that still moves from an act before); and
    /// a pane under the others that draws over it. A pane that is under no pane now loses its holes. Work: the shown panes of the screen, for each pane under. The caller
    /// disables implicit actions; this act's moves are not on the panes' layers yet.
    func cut(_ under: [PaneHostView], by movers: [Change], still: Bool, _ token: MotionSpring) {
        var kept = self.under.map(\.host).filter { host in !host.isHidden && !under.contains { $0 === host } }
        // A camera's move (a split that scrolls the view) moves the panes through their places on each frame, but not
        // a pane that a close took out, which is in no layout: its holes would lag the panes over it by the camera's
        // travel. Such a pane goes now, as at the motion's end (`keepsDeparted`).
        if still, token == .scroll, let screen = kept.first?.superview as? ScreenContentView {
            if screen.context.hideRetiredShown(of: screen.screenID) { screen.context.afterCommit { [weak screen] in screen?.releaseDeparted() } }
            kept = []
        }
        let lower = under + (still ? kept : [])
        let ids = Set(lower.map(ObjectIdentifier.init))
        for (id, host) in cuts where !ids.contains(id) { Self.uncut(host) }
        cuts = cuts.filter { ids.contains($0.key) }
        guard let screen = lower.first?.superview else { return }
        let moving = Set(movers.map { ObjectIdentifier($0.host) })
        let placed = still ? screen.subviews.compactMap { $0 as? PaneHostView }
            .filter { !$0.isHidden && $0.alphaValue > 0 && !ids.contains(ObjectIdentifier($0)) && !moving.contains(ObjectIdentifier($0)) }
            .compactMap { host in host.layer.map { Change(host: host, old: $0.frame, new: $0.frame) } } : []
        let current = "pane.commit.\(serial)", order = screen.subviews.map(ObjectIdentifier.init)
        let index = { (host: PaneHostView) in order.firstIndex(of: ObjectIdentifier(host)) ?? -1 }
        for host in lower {
            guard let clip = host.clipView.layer, let layer = host.layer else { continue }
            // Two panes under the others (closed by two acts) are at one `zPosition`: the later view draws over the earlier.
            let above = lower.filter { index($0) > index(host) }.compactMap { over in over.layer.map { Change(host: over, old: $0.frame, new: $0.frame) } }
            let below = Self.shifts(of: layer)
            let area = Self.reach(of: screen.convert(host.clipView.bounds, from: host.clipView), below.values)
            var had: [ObjectIdentifier: PaneHoleMaskLayer] = [:]
            for mask in Self.holes(of: clip) { if let cutter = mask.cutter { had[cutter] = mask } }
            // The mask's coordinates: the clip's, less its bounds origin, at the rest place of the pane under.
            let shift = host.clipView.convert(CGPoint.zero, from: screen)
            func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: shift.x - clip.bounds.minX, dy: shift.y - clip.bounds.minY) }
            // The first mask is at the clip's bounds, on the clip or under the clip's rounded mask (whose coordinates are
            // the clip's: it sits at the clip's origin, `+ClipMask`). Each other mask is at the origin of the one before.
            let top = clip.mask.flatMap { $0.name == Self.clipMaskName ? $0 : nil } ?? clip
            let size = CGRect(origin: .zero, size: clip.bounds.size)
            var masks: [PaneHoleMaskLayer] = []
            // In the order of the panes' ids: a probe reads the holes in the same order on each run.
            for change in (movers + placed + above).sorted(by: { $0.host.pane.rawValue < $1.host.pane.rawValue }) where change.host !== host {
                guard let over = change.host.layer else { continue }
                // The hole's moves: the pane's own, less the pane under's, act by act (the keys of one act are one key).
                var moves = Self.shifts(of: over)
                if moving.contains(ObjectIdentifier(change.host)) { moves[current] = Shift(origin: change.origin, size: change.size) }
                guard Self.meets(Self.reach(of: change.new, moves.values), area) else { continue }
                for (act, move) in below {
                    var hole = moves[act] ?? Shift(template: move.template)
                    hole.origin.x -= move.origin.x
                    hole.origin.y -= move.origin.y
                    moves[act] = hole
                }
                let mask = had.removeValue(forKey: ObjectIdentifier(change.host)) ?? PaneHoleMaskLayer()
                mask.cutter = ObjectIdentifier(change.host)
                let rest = local(change.new)
                mask.place(masks.isEmpty ? clip.bounds : size, hole: rest,
                           reach: Self.reach(of: rest, moves.values))
                for (act, move) in moves {
                    mask.moveHole(by: move.origin, size: move.size) { part, origin, size in
                        if let template = move.template {
                            copy(template, onto: part, key: act, origin: origin, size: size)
                        } else {
                            self.move(part, token, origin: origin, size: size)
                        }
                    }
                }
                masks.append(mask)
            }
            // A mask of a pane that cuts no more goes, and is the mask of no layer.
            for mask in had.values { mask.mask = nil }
            guard let first = masks.first else {
                Self.uncut(host)
                cuts[ObjectIdentifier(host)] = nil
                continue
            }
            for (mask, next) in zip(masks, masks.dropFirst().map { Optional($0) } + [nil]) where mask.mask !== next { mask.mask = next }
            if top.mask !== first { top.mask = first }
            cuts[ObjectIdentifier(host)] = host
        }
    }

    /// Each pane under another pane shows whole again: the motion ends. The one place that takes the holes away at an
    /// end: ``finish()`` runs it, and every end comes there (the time is spent, a change shows in one frame, a cancel).
    func uncutAll() {
        for host in cuts.values { Self.uncut(host) }
        cuts = [:]
    }

    /// The hole masks on `clip`, in their order: under the clip's rounded mask, when it has one.
    static func holes(of clip: CALayer) -> [PaneHoleMaskLayer] {
        var next = clip.mask?.name == clipMaskName ? clip.mask?.mask : clip.mask
        var found: [PaneHoleMaskLayer] = []
        while let hole = next as? PaneHoleMaskLayer {
            found.append(hole)
            next = hole.mask
        }
        return found
    }

    /// The moves in flight on a pane host's `layer`, by act (the key of its animations less the key path): each act's
    /// `position` and `bounds.size` start values as a move of the layer's frame, with one of its animations.
    static func shifts(of layer: CALayer) -> [String: Shift] {
        var found: [String: (point: CGPoint, size: CGSize, template: CABasicAnimation)] = [:]
        for key in layer.animationKeys() ?? [] where key.hasPrefix("pane.commit.") {
            guard let animation = layer.animation(forKey: key) as? CABasicAnimation, animation.isAdditive, let path = animation.keyPath,
                  path == "position" || path == "bounds.size", key.hasSuffix("." + path), let value = animation.fromValue as? NSValue else { continue }
            let act = String(key.dropLast(path.count + 1))
            // The act's start in absolute time (the render server set it at the act's commit; 0: not committed yet,
            // so a copy added now begins at the same commit).
            let template = (animation.copy() as? CABasicAnimation) ?? animation
            if template.beginTime != 0 { template.beginTime = layer.convertTime(template.beginTime, to: nil) }
            var entry = found[act] ?? (point: .zero, size: .zero, template: template)
            if path == "position" { entry.point = value.pointValue } else { entry.size = value.sizeValue }
            found[act] = entry
        }
        let anchor = layer.anchorPoint
        return found.mapValues { entry in
            Shift(origin: CGPoint(x: entry.point.x - anchor.x * entry.size.width, y: entry.point.y - anchor.y * entry.size.height),
                  size: entry.size, template: entry.template)
        }
    }

    /// Adds a move of `part` with `template`'s spring and start (an act before): the part goes on in step with the pane
    /// whose move it copies. ``finish()`` takes it away with the motion's other moves.
    private func copy(_ template: CABasicAnimation, onto part: CALayer, key act: String, origin: CGPoint, size: CGSize) {
        let anchor = part.anchorPoint
        let point = CGPoint(x: origin.x + anchor.x * size.width, y: origin.y + anchor.y * size.height)
        let values: [(path: String, from: NSValue, moves: Bool)] = [("position", NSValue(point: point), point != .zero),
                                                                    ("bounds.size", NSValue(size: size), size != .zero)]
        for value in values where value.moves {
            guard let animation = template.copy() as? CABasicAnimation else { continue }
            if animation.beginTime != 0 { animation.beginTime = part.convertTime(animation.beginTime, from: nil) }
            animation.keyPath = value.path
            animation.fromValue = value.from
            animation.toValue = value.path == "position" ? NSValue(point: .zero) : NSValue(size: .zero)
            animation.isAdditive = true
            let key = "\(act).\(value.path)"
            part.add(animation, forKey: key)
            moved.append((layer: part, key: key))
        }
    }

    private static func uncut(_ host: PaneHostView) {
        guard let clip = host.clipView.layer else { return }
        if clip.mask is PaneHoleMaskLayer {
            clip.mask = nil
        } else if let round = clip.mask, round.name == clipMaskName, round.mask is PaneHoleMaskLayer {
            round.mask = nil
        }
    }

    /// Every place of `rect` in `moves`: each move starts its offset away and ends at none, on a spring that does not
    /// pass its end, so each edge stays between its rest and its rest plus the sum of the offsets on its side. That
    /// holds for a damping of 1 or more: every layout spring has 1, and a Debug Settings override cannot go under 1
    /// (`TunableKind.springDampingRange`).
    static func reach(of rect: CGRect, _ moves: some Sequence<Shift>) -> CGRect {
        var low = CGPoint(x: rect.minX, y: rect.minY), high = CGPoint(x: rect.maxX, y: rect.maxY)
        for move in moves {
            low.x += min(0, move.origin.x)
            low.y += min(0, move.origin.y)
            high.x += max(0, move.origin.x + move.size.width)
            high.y += max(0, move.origin.y + move.size.height)
        }
        return CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y)
    }

    /// Whether two rects share more than a hairline.
    private static func meets(_ one: CGRect, _ other: CGRect) -> Bool {
        let common = one.intersection(other)
        return !common.isNull && common.width > 0.5 && common.height > 0.5
    }
}
