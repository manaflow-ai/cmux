import AppKit
import CmuxNextDesign
import QuartzCore

/// The panes under moving panes show only outside them: a zoom's covered panes, an unzoom's panes that come back, and
/// a close's departed panes under one or more growing/shifting neighbours.
extension PaneCommitMotion {
    /// Each pane in `under` shows only outside every overlapping moving pane in `changes` until the motion's end:
    /// a chain of ``PaneHoleMaskLayer``s on its clip whose holes move with `changes` on `token`. Single-pane moves use
    /// one mask layer directly; multi-neighbour moves (such as closing the middle pane of three) chain one mask per
    /// overlapping neighbour so translucent panes never bleed through any of them. Interrupted acts reuse existing mask
    /// layers matched by moving host identity (`cutterID`) so additive animations never drift; a new mask also gets what
    /// is left of the acts before (``PaneEarlierMove``). The caller disables implicit actions.
    func cut(_ under: [PaneHostView], by changes: [Change], _ token: MotionSpring) {
        let ids = changes.isEmpty ? Set<ObjectIdentifier>() : Set(under.map(ObjectIdentifier.init))
        for (id, host) in cuts where !ids.contains(id) { Self.uncut(host.clipView.layer) }
        cuts = cuts.filter { ids.contains($0.key) }
        guard !changes.isEmpty, let screen = changes[0].host.superview else { return }
        let activeCutters = Set(
            screen.subviews.compactMap { $0 as? PaneHostView }
                .filter { !$0.isHidden && $0.alphaValue > 0 }
                .map(ObjectIdentifier.init)
        )
        let current = "pane.commit.\(serial)"
        var earlier: [ObjectIdentifier: [String: PaneEarlierMove]] = [:]
        for change in changes { earlier[ObjectIdentifier(change.host)] = change.host.layer.map { PaneEarlierMove.moves(on: $0, besides: current) } }
        for host in under {
            let id = ObjectIdentifier(host)
            guard let clip = host.clipView.layer else { continue }
            // A pane that this act took out can still move with an act before, and its clip and holes with it.
            let rides = host.layer.map { PaneEarlierMove.moves(on: $0, besides: current) } ?? [:]
            let hostRect = PaneEarlierMove.reach(of: host.clipView.convert(host.clipView.bounds, to: screen), rides.values).insetBy(dx: -1, dy: -1)
            let existing = Self.maskChain(of: clip)
            let existingByCutter = Dictionary(existing.compactMap { mask in mask.cutterID.map { ($0, mask) } },
                                              uniquingKeysWith: { first, _ in first })
            let updated = changes.filter { change in
                guard change.host !== host else { return false }
                return existingByCutter[ObjectIdentifier(change.host)] != nil
                    || PaneEarlierMove.reach(of: change.old.union(change.new), (earlier[ObjectIdentifier(change.host)] ?? [:]).values).intersects(hostRect)
            }
            let updatedIDs = Set(updated.map { ObjectIdentifier($0.host) })
            let retained = host.isLeaving ? existing.filter { mask in
                guard let cutterID = mask.cutterID, cutterID != id, !updatedIDs.contains(cutterID) else { return false }
                return activeCutters.contains(cutterID)
            } : []
            guard !updated.isEmpty || !retained.isEmpty else {
                Self.uncut(clip)
                cuts[id] = nil
                continue
            }
            if updated.isEmpty && retained.count == existing.count {
                cuts[id] = host
                continue
            }
            _ = Self.detachMaskChain(from: clip)
            let shift = host.clipView.convert(CGPoint.zero, from: screen)
            func local(_ rect: CGRect) -> CGRect {
                rect.offsetBy(dx: shift.x - clip.bounds.minX, dy: shift.y - clip.bounds.minY)
            }
            var chain: [PaneHoleMaskLayer] = []
            chain.reserveCapacity(retained.count + updated.count)
            for mask in retained {
                mask.frame = chain.isEmpty ? clip.bounds : CGRect(origin: .zero, size: clip.bounds.size)
                chain.append(mask)
            }
            for change in updated {
                let cutterID = ObjectIdentifier(change.host)
                let reused = existingByCutter[cutterID]
                let mask = reused ?? PaneHoleMaskLayer()
                mask.cutterID = cutterID
                let maskBounds = chain.isEmpty ? clip.bounds : CGRect(origin: .zero, size: clip.bounds.size)
                let hole = local(change.new), old = local(change.old)
                // A reused mask got the acts before in the act that made it.
                let before = reused == nil ? PaneEarlierMove.hole(of: earlier[cutterID] ?? [:], less: rides) : [:]
                mask.place(maskBounds, hole: hole, from: PaneEarlierMove.reach(of: old.union(hole), before.values))
                mask.moveHole(from: old) { part, origin, size in move(part, token, origin: origin, size: size) }
                moved += PaneEarlierMove.add(before, toHoleOf: mask)
                chain.append(mask)
            }
            for index in 0..<(chain.count - 1) { chain[index].mask = chain[index + 1] }
            chain.last?.mask = nil
            if clip.mask !== chain[0] { clip.mask = chain[0] }
            cuts[id] = host
        }
    }

    /// Masks returning panes' overlay chrome during an unzoom under the same cutout as their content so borders, rings
    /// and dims never draw unmasked over a shrinking translucent pane. When a ring carries an exclusion `CAShapeLayer`
    /// (`PaneOverlayView.setExcluded(_:)`), chains the `PaneHoleMaskLayer` behind `shape.mask`; any other non-hole
    /// mask falls back to a discrete render-server opacity step until `duration`. A new mask also gets what is left of
    /// the acts before (``PaneEarlierMove``), as a content mask does.
    func cutChrome(_ others: [PaneHostView], by change: Change, _ token: MotionSpring, duration: TimeInterval) {
        let ids = Set(others.map(ObjectIdentifier.init))
        for (id, host) in chromeCuts where !ids.contains(id) {
            host.chrome.layer?.removeAnimation(forKey: Self.endOpacityKey)
            Self.uncut(host.chrome.layer)
        }
        chromeCuts = chromeCuts.filter { ids.contains($0.key) }
        let cutterID = ObjectIdentifier(change.host)
        // An unzoom in a zoom's motion: the pane that closes still goes on with the rest of the zoom, and a zoom took
        // every chrome mask away, so each mask here is new.
        let current = "pane.commit.\(serial)"
        let earlier = change.host.layer.map { PaneEarlierMove.moves(on: $0, besides: current) } ?? [:]
        for host in others {
            guard let ring = host.chrome.layer, ring.opacity > 0 else { continue }
            let target: CALayer
            if ring.mask == nil || ring.mask is PaneHoleMaskLayer {
                target = ring
            } else if let shape = ring.mask as? CAShapeLayer, shape.mask == nil || shape.mask is PaneHoleMaskLayer {
                target = shape
            } else {
                addEndOpacityStep(from: 0, to: ring.opacity, after: duration, on: ring)
                chromeCuts[ObjectIdentifier(host)] = host
                continue
            }
            ring.removeAnimation(forKey: Self.endOpacityKey)
            let existing = Self.detachMaskChain(from: target)
            let reused = existing.first(where: { $0.cutterID == cutterID })
            let mask = reused ?? PaneHoleMaskLayer()
            mask.cutterID = cutterID
            let bounds = CGRect(origin: .zero, size: host.bounds.size)
            let dx = -host.frame.minX, dy = -host.frame.minY
            let hole = change.new.offsetBy(dx: dx, dy: dy), old = change.old.offsetBy(dx: dx, dy: dy)
            // The mask is in the ring's coordinates (its host's, in the overlay plane) and goes with the ring, so the hole
            // gets its pane's moves less the ring's own. A move is a change of a frame: the same in any frame of reference
            // that differs by a shift, as the screen's and the ring's do. A reused mask got the acts before when it was made.
            let before = reused == nil ? PaneEarlierMove.hole(of: earlier, less: PaneEarlierMove.moves(on: ring, besides: current)) : [:]
            mask.place(bounds, hole: hole, from: PaneEarlierMove.reach(of: old.union(hole), before.values))
            mask.moveHole(from: old) { part, origin, size in move(part, token, origin: origin, size: size) }
            moved += PaneEarlierMove.add(before, toHoleOf: mask)
            target.mask = mask
            chromeCuts[ObjectIdentifier(host)] = host
        }
    }

    /// Clears overlay chrome cutouts and fallback opacity steps when no unzoom is running.
    func uncutChrome() {
        for host in chromeCuts.values {
            host.chrome.layer?.removeAnimation(forKey: Self.endOpacityKey)
            Self.uncut(host.chrome.layer)
        }
        chromeCuts = [:]
    }

    /// Each pane under moving panes (and any masked overlay chrome) shows whole again: the motion ends.
    func uncutAll() {
        for host in cuts.values { Self.uncut(host.clipView.layer) }
        cuts = [:]
        uncutChrome()
    }

    /// A probe's note while `debug.motion` records, for each frame tick of a move with panes over others (a zoom, an
    /// unzoom, a close): each picture of pane content that shows, as the render server shows it now, in the screen's
    /// points. `layout.pictures: PANE live|last X Y W H z Z [hole X Y W H]...; ...`. `live` is a pane's content (its
    /// last-frame giver, else its clip), `last` an unzoom's last frame; a content that is hidden under a last frame is
    /// not listed; each `hole` is where a pane under others does not show, one for each pane over it. A reader asserts
    /// that two pictures meet only inside the union of the lower one's holes: at most one picture at each point.
    func notePictures() {
        guard let screen = (raised?.host ?? cuts.values.first)?.superview else { return }
        var pictures: [String] = []
        for case let host as PaneHostView in screen.subviews where !host.isHidden {
            guard let layer = host.layer, let clip = host.clipView.layer, Self.shows(layer) else { continue }
            let at = Self.presented(layer).frame
            let shown = Self.presented(clip).frame.offsetBy(dx: at.minX, dy: at.minY)
            // The host clips to its bounds as the render server shows them: a growing pane draws no more than that.
            let drawn = shown.intersection(at)
            var place = " z \(Int(layer.zPosition))"
            for parts in Self.maskChain(of: clip).compactMap(\.sublayers) where parts.count == 4 {
                // The parts are above, below, left and right of the hole, in the clip's coordinates less its bounds origin.
                let edge = parts.map { Self.presented($0).frame }
                let hole = CGRect(x: edge[2].maxX, y: edge[0].maxY, width: edge[3].minX - edge[2].maxX, height: edge[1].minY - edge[0].maxY)
                place += " hole " + Self.text(hole.offsetBy(dx: shown.minX, dy: shown.minY))
            }
            let giver = host.content.paneCommitMotionLastFrameGiver
            if (giver?.layer).map({ Self.shows($0) }) ?? true {
                let live = giver.map { host.convert($0.bounds, from: $0).offsetBy(dx: at.minX, dy: at.minY) } ?? shown
                pictures.append("\(host.pane.rawValue) live \(Self.text(live.intersection(drawn)))\(place)")
            }
            if let last = lastFrame, last.superview === host.clipView, let picture = last.layer, Self.shows(picture) {
                pictures.append("\(host.pane.rawValue) last \(Self.text(last.frame.offsetBy(dx: shown.minX, dy: shown.minY).intersection(drawn)))\(place)")
            }
        }
        MotionTrace.note("layout.pictures: " + pictures.joined(separator: "; "))
    }

    private static func presented(_ layer: CALayer) -> CALayer { layer.presentation() ?? layer }
    private static func shows(_ layer: CALayer) -> Bool { !layer.isHidden && presented(layer).opacity > 0.01 }
    private static func text(_ rect: CGRect) -> String {
        rect.isNull ? "none" : String(format: "%.1f %.1f %.1f %.1f", rect.minX, rect.minY, rect.width, rect.height)
    }

    private static func maskChain(of layer: CALayer) -> [PaneHoleMaskLayer] {
        var chain: [PaneHoleMaskLayer] = []
        var cursor = layer.mask as? PaneHoleMaskLayer
        while let current = cursor {
            chain.append(current)
            cursor = current.mask as? PaneHoleMaskLayer
        }
        return chain
    }

    private static func detachMaskChain(from layer: CALayer) -> [PaneHoleMaskLayer] {
        var existing: [PaneHoleMaskLayer] = []
        var cursor = layer.mask as? PaneHoleMaskLayer
        if cursor != nil { layer.mask = nil }
        while let current = cursor {
            let next = current.mask as? PaneHoleMaskLayer
            current.mask = nil
            existing.append(current)
            cursor = next
        }
        return existing
    }

    private static func uncut(_ layer: CALayer?) {
        guard let layer else { return }
        if layer.mask is PaneHoleMaskLayer {
            _ = detachMaskChain(from: layer)
        } else if let shape = layer.mask as? CAShapeLayer, shape.mask is PaneHoleMaskLayer {
            _ = detachMaskChain(from: shape)
        }
    }
}
