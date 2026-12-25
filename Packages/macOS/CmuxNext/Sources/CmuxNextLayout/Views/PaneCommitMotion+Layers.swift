import AppKit
import CmuxNextDesign
import QuartzCore

/// What a pane's move puts on layers: the moves themselves, render-server completion steps, direct rounded clip state,
/// opaque ground strips beside shrinking panes, the move of a pane's ring, scroll reconciliation for departed hosts,
/// end-append start geometry, and where a new divider line starts.
extension PaneCommitMotion {
    /// The name of each ground strip's layer.
    static let groundName = "pane.commit.ground"
    /// The animation key for discrete render-server completion opacity steps.
    static let endOpacityKey = "pane.commit.end.opacity"
    /// The `zPosition` of a pane host's layer while a move keeps the pane under the others.
    static let underZ: CGFloat = -1

    /// Pre-change scroll container metadata for a pane, captured before `reconcile` replaces `baseGeometry`.
    struct ScrollBasis {
        let scrollsStrip: Bool
        let rowColumn: ColumnID?
        let areaID: SplitID?
    }

    /// A departed host kept beneath moving panes until the motion ends, with its original `zPosition`, scroll basis,
    /// and render-server opacity-step deadline so expired hosts are never re-armed from opacity `1`.
    struct UnderEntry {
        let host: PaneHostView
        let z: CGFloat
        let scrollsStrip: Bool
        let rowColumn: ColumnID?
        let areaID: SplitID?
        var lastOffset: CGPoint
        var expiresAt: CFTimeInterval
        var expired = false
    }

    /// Snapshots scroll container metadata for every visible pane host while `screen.baseGeometry` is still pre-change.
    static func scrollBases(on screen: ScreenContentView) -> [PaneID: ScrollBasis] {
        let base = screen.baseGeometry
        var bases: [PaneID: ScrollBasis] = [:]
        for case let host as PaneHostView in screen.subviews where !host.isHidden {
            let pane = host.pane
            let isFloating = base.floatingCards[pane] != nil
            let scrollsStrip = !isFloating && !host.isDocked && base.isColumns && base.scrolls(pane: pane)
            bases[pane] = ScrollBasis(
                scrollsStrip: scrollsStrip,
                rowColumn: isFloating ? nil : base.rowColumnOfPane[pane],
                areaID: isFloating ? nil : base.scrollAreaOfPane[pane]
            )
        }
        return bases
    }

    /// Adds a move to `layer`: it shows `origin` away from its place and `size` larger than its size, and goes to
    /// both. An interrupted move is retargeted from the exact value the render server shows now, so its old springs
    /// cannot compose with the new bounds and leave the pane outside its legal envelope.
    func move(_ layer: CALayer, _ token: MotionSpring, origin: CGPoint, size: CGSize) {
        let owedPosition = takeOver(layer, "position")
        let owedSize = takeOver(layer, "bounds.size")
        let anchor = layer.anchorPoint
        let combinedSize = CGSize(width: size.width + owedSize.x, height: size.height + owedSize.y)
        // `owedPosition - anchor * owedSize` is the current frame residual. Adding the new size's anchor
        // contribution turns that residual into the new position animation's starting value.
        let point = CGPoint(x: origin.x + owedPosition.x + anchor.x * size.width,
                            y: origin.y + owedPosition.y + anchor.y * size.height)
        if point != .zero { add("position", from: NSValue(point: point), to: NSValue(point: .zero), on: layer, token) }
        guard combinedSize != .zero else { return }
        add("bounds.size", from: NSValue(size: combinedSize), to: NSValue(size: .zero), on: layer, token)
        hideUntilItHasRoom(layer, token, size: combinedSize)
    }

    /// Takes the additive value of this pane motion at the current media time and removes its old animations.
    /// Other animations on the layer remain untouched. The returned value is relative to the layer's model value.
    private func takeOver(_ layer: CALayer, _ keyPath: String) -> CGPoint {
        let owned = Set(moved.compactMap { entry -> String? in
            guard entry.layer === layer, let animation = layer.animation(forKey: entry.key),
                  let path = (animation as? CAPropertyAnimation)?.keyPath,
                  path == keyPath || path.hasPrefix(keyPath + ".") else { return nil }
            return entry.key
        })
        guard !owned.isEmpty else { return .zero }
        let now = CACurrentMediaTime()
        let owed = MotionPath.offset(of: layer, keyPath, at: now) { owned.contains($0) }
        for key in owned { layer.removeAnimation(forKey: key) }
        moved.removeAll { $0.layer === layer && owned.contains($0.key) }
        return owed
    }

    /// A layer that a move starts with less than no room shows nothing until the move gives it room.
    func hideUntilItHasRoom(_ layer: CALayer, _ token: MotionSpring, size: CGSize) {
        let rest = layer.bounds.size
        guard rest.width + size.width < 0 || rest.height + size.height < 0 else { return }
        func left(_ rest: CGFloat, _ change: CGFloat) -> Double { rest + change < 0 ? max(0, Double(rest / -change)) : 1 }
        let key = "pane.commit.\(serial).room"
        layer.add(Motion.panes.hiddenUntil(token, left: min(left(rest.width, size.width), left(rest.height, size.height))), forKey: key)
        moved.append((layer: layer, key: key))
    }

    /// Adds one animation of this motion to `layer`; ``finish()`` takes it away.
    func add(_ keyPath: String, from: NSValue, to: NSValue, on layer: CALayer, _ token: MotionSpring) {
        let animation = Motion.panes.springAnimation(token, keyPath, from: from, to: to)
        animation.isAdditive = true
        let key = "pane.commit.\(serial).\(keyPath)"
        layer.add(animation, forKey: key)
        moved.append((layer: layer, key: key))
    }

    /// Attaches a discrete render-server opacity step (`from` until `duration`, then `to` held forward) in the active
    /// transaction so completion visibility never depends on the main thread reaching ``finish()`` on time.
    func addEndOpacityStep(from: Float, to: Float, after duration: TimeInterval, on layer: CALayer, track: Bool = true) {
        layer.add(Motion.panes.stepOpacity(from: from, to: to, after: duration), forKey: Self.endOpacityKey)
        if track, !moved.contains(where: { $0.layer === layer && $0.key == Self.endOpacityKey }) {
            moved.append((layer: layer, key: Self.endOpacityKey))
        }
    }

    /// Rounds a moving clip directly via GPU-cheap `cornerRadius` + `masksToBounds` (zero offscreen `CALayer.mask`
    /// render pass) when its content rounds itself at rest. Restored in ``restoreRoundedClips()``.
    func roundMovingClip(of change: Change) {
        let host = change.host, radius = host.contentRoundsItselfWith
        guard radius >= 0.5, let clip = host.clipView.layer else { return }
        let id = ObjectIdentifier(clip)
        if roundedClips[id] == nil {
            roundedClips[id] = (host: host, layer: clip, radius: clip.cornerRadius, curve: clip.cornerCurve, masksToBounds: clip.masksToBounds)
        }
        clip.cornerRadius = radius
        clip.cornerCurve = .circular
        clip.masksToBounds = true
    }

    /// Restores the clip corner state saved by ``roundMovingClip(of:)`` at the motion's end.
    func restoreRoundedClips() {
        for saved in roundedClips.values {
            if saved.host.contentRoundsItselfWith >= 0.5 {
                saved.layer.cornerRadius = saved.radius
                saved.layer.cornerCurve = saved.curve
            }
            saved.layer.masksToBounds = saved.masksToBounds
        }
        roundedClips = [:]
    }

    /// Opaque ground strips beside and below a shrinking pane's already-final content until its moving clip reaches
    /// rest. Translucent/see-through colors (`alpha < 1`) emit zero strips (matching `PaneClipView` and
    /// `PaneHostView+LateGround`), and strips are always inserted below `clip` / content (`zPosition = -1`).
    func showGround(beside change: Change, duration: TimeInterval) {
        let id = ObjectIdentifier(change.host)
        guard let host = change.host.layer else { return }
        let clip = change.host.clipView.layer
        guard !change.comes, holds[id] == nil, let color = change.host.content.paneGroundColor, color.alpha >= 1 else {
            if grounds[id] != nil {
                for strip in Self.strips(of: host) + (clip.map(Self.strips(of:)) ?? []) { strip.removeFromSuperlayer() }
                grounds[id] = nil
            }
            return
        }
        let inClip = clip.map { clip in moved.contains { $0.layer === clip } } ?? false
        let layer = inClip ? clip ?? host : host
        let had = grounds[id]?.extent ?? .zero
        let extent = CGSize(width: max(had.width, change.old.width), height: max(had.height, change.old.height))
        let new = change.new.size, room = CGSize(width: extent.width - new.width, height: extent.height - new.height)
        let edge = inClip ? change.host.clipView.bounds.size : new
        var rects: [CGRect] = []
        if room.width > 0 {
            rects.append(CGRect(x: edge.width, y: 0, width: room.width, height: edge.height + max(0, room.height)))
        }
        if room.height > 0 {
            rects.append(CGRect(x: 0, y: edge.height, width: edge.width, height: room.height))
        }
        for strip in Self.strips(of: host) + (clip.map(Self.strips(of:)) ?? []) { strip.removeFromSuperlayer() }
        grounds[id] = rects.isEmpty ? nil : (layer: layer, extent: extent)
        for rect in rects {
            let strip = CALayer()
            strip.name = Self.groundName
            strip.backgroundColor = color
            strip.frame = rect
            strip.zPosition = -1
            layer.insertSublayer(strip, at: 0)
            addEndOpacityStep(from: 1, to: 0, after: duration, on: strip, track: false)
        }
    }

    /// The ground strips on a layer.
    static func strips(of layer: CALayer) -> [CALayer] {
        (layer.sublayers ?? []).filter { $0.name == groundName }
    }

    /// Keeps departed panes visible beneath moving panes until `duration`, with a render-server opacity step hiding
    /// them at `duration` even if the main thread stalls past the motion's end. Hosts whose previous step deadline
    /// already passed (or whose presentation layer already stepped to `0`) are never re-armed from opacity `1`.
    func keepUnder(_ hosts: [PaneHostView], on screen: ScreenContentView, scrollBases: [PaneID: ScrollBasis], duration: TimeInterval) {
        under.removeAll { entry in
            guard !entry.host.isLeaving else { return false }
            entry.host.layer?.removeAnimation(forKey: Self.endOpacityKey)
            entry.host.layer?.zPosition = entry.z
            return true
        }
        let now = CACurrentMediaTime()
        for index in under.indices {
            guard let layer = under[index].host.layer else { continue }
            let steppedToZero = under[index].expired
                || now >= under[index].expiresAt
                || (layer.presentation().map { $0.opacity <= 0.001 } ?? false)
            if steppedToZero {
                under[index].expired = true
                if layer.animation(forKey: Self.endOpacityKey) == nil {
                    addEndOpacityStep(from: 0, to: 0, after: 0, on: layer)
                }
                continue
            }
            under[index].expiresAt = now + duration
            addEndOpacityStep(from: layer.opacity, to: 0, after: duration, on: layer)
        }
        for host in hosts {
            host.chrome.isHidden = true
            guard let layer = host.layer, !under.contains(where: { $0.host === host }) else { continue }
            let basis = scrollBases[host.pane] ?? ScrollBasis(scrollsStrip: false, rowColumn: nil, areaID: nil)
            let offset = Self.scrollOffset(scrollsStrip: basis.scrollsStrip, rowColumn: basis.rowColumn, areaID: basis.areaID, on: screen)
            under.append(UnderEntry(host: host, z: layer.zPosition, scrollsStrip: basis.scrollsStrip,
                                    rowColumn: basis.rowColumn, areaID: basis.areaID, lastOffset: offset,
                                    expiresAt: now + duration))
            layer.zPosition = Self.underZ
            addEndOpacityStep(from: layer.opacity, to: 0, after: duration, on: layer)
        }
    }

    /// Shifts retired `under` hosts by any strip/row/area scroll delta while a commit motion runs so they stay locked
    /// beneath their scrolling neighbours and cutouts instead of drifting behind the CPU scroll spring.
    func reconcileUnderScroll(on screen: ScreenContentView) {
        guard inFlight, !under.isEmpty else { return }
        var begun = false
        for index in under.indices {
            let entry = under[index]
            let next = Self.scrollOffset(scrollsStrip: entry.scrollsStrip, rowColumn: entry.rowColumn, areaID: entry.areaID, on: screen)
            let dx = next.x - entry.lastOffset.x, dy = next.y - entry.lastOffset.y
            guard abs(dx) > 0.01 || abs(dy) > 0.01 else { continue }
            if !begun {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                begun = true
            }
            entry.host.setFrameOrigin(CGPoint(x: entry.host.frame.minX + dx, y: entry.host.frame.minY + dy))
            under[index].lastOffset = next
        }
        if begun { CATransaction.commit() }
    }

    private static func scrollOffset(scrollsStrip: Bool, rowColumn: ColumnID?, areaID: SplitID?, on screen: ScreenContentView) -> CGPoint {
        let strip = scrollsStrip ? screen.stripShift : 0
        let area = areaID.flatMap { screen.areaScrolls[$0]?.state.spring.value } ?? 0
        let row = rowColumn.flatMap { screen.rowScrolls[$0]?.state.spring.value } ?? 0
        return CGPoint(x: strip - area, y: -row)
    }

    /// A pane's ring (its border, focus ring and dim, in the layout's overlay plane) gets the pane's move, and each
    /// of its layers the change of size.
    func moveRing(of change: Change, _ token: MotionSpring) {
        let chrome = change.host.chrome
        guard let ring = chrome.layer else { return }
        if chrome.frame.size != change.host.bounds.size { chrome.setFrameSize(change.host.bounds.size) }
        move(ring, token, origin: change.origin, size: change.size)
        guard change.size != .zero else { return }
        for layer in ring.sublayers ?? [] { move(layer, token, origin: .zero, size: change.size) }
    }

    /// Opening start rect for an end-appended or prepended tiled pane (e.g. a fitting new column or row) whose target
    /// `rect` has zero overlap with any displaced pane's previous rect. Collapses to the edge abutting its closest
    /// staying neighbour (leading edge when appended, trailing edge when prepended).
    static func endAppendStart(of rect: CGRect, among staying: [Change]) -> CGRect? {
        var best: (gap: CGFloat, match: CGFloat, start: CGRect)?
        func consider(gap: CGFloat, overlap: CGFloat, span: CGFloat, start: CGRect) {
            guard gap >= -1, overlap > 0.5, span > 0 else { return }
            let roundedGap = max(0, gap.rounded()), match = overlap / span
            if let current = best, roundedGap > current.gap || (roundedGap == current.gap && match <= current.match) { return }
            best = (roundedGap, match, start)
        }
        for change in staying {
            let now = change.new
            let yOverlap = min(now.maxY, rect.maxY) - max(now.minY, rect.minY)
            if yOverlap > 0.5 {
                let ySpan = max(rect.height, now.height)
                if now.maxX <= rect.minX + 1 {
                    consider(gap: rect.minX - now.maxX, overlap: yOverlap, span: ySpan,
                             start: CGRect(x: rect.minX, y: rect.minY, width: 0, height: rect.height))
                } else if now.minX >= rect.maxX - 1 {
                    consider(gap: now.minX - rect.maxX, overlap: yOverlap, span: ySpan,
                             start: CGRect(x: rect.maxX, y: rect.minY, width: 0, height: rect.height))
                }
            }
            let xOverlap = min(now.maxX, rect.maxX) - max(now.minX, rect.minX)
            if xOverlap > 0.5 {
                let xSpan = max(rect.width, now.width)
                if now.maxY <= rect.minY + 1 {
                    consider(gap: rect.minY - now.maxY, overlap: xOverlap, span: xSpan,
                             start: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 0))
                } else if now.minY >= rect.maxY - 1 {
                    consider(gap: now.minY - rect.maxY, overlap: xOverlap, span: xSpan,
                             start: CGRect(x: rect.minX, y: rect.maxY, width: rect.width, height: 0))
                }
            }
        }
        return best?.start
    }

    /// How far a new divider line whose frame is `line` starts from its place: with the edge of the pane of `change`
    /// that the line is on, when that pane comes. Nil: the line is on no moving edge of that pane.
    static func edge(of change: Change, at line: CGRect) -> CGPoint? {
        guard change.comes else { return nil }
        let old = change.old, new = change.new
        let reach = max(4, min(line.width, line.height))
        // The pane opens from where it starts (an edge, or the seam between its neighbours): a line on an edge that
        // moves starts there.
        var offset: CGPoint?
        if old.width == 0, line.height >= line.width, line.minY < new.maxY, line.maxY > new.minY {
            if abs(line.midX - new.minX) <= reach { offset = CGPoint(x: old.minX - new.minX, y: 0) }
            if abs(line.midX - new.maxX) <= reach { offset = CGPoint(x: old.maxX - new.maxX, y: 0) }
        }
        if old.height == 0, line.width >= line.height, line.minX < new.maxX, line.maxX > new.minX {
            if abs(line.midY - new.minY) <= reach { offset = CGPoint(x: 0, y: old.minY - new.minY) }
            if abs(line.midY - new.maxY) <= reach { offset = CGPoint(x: 0, y: old.maxY - new.maxY) }
        }
        return offset.flatMap { abs($0.x) + abs($0.y) > 0.5 ? $0 : nil }
    }
}

extension PaneHostView {
    /// Whether this pane's ring is hidden: the host is hidden, or a move keeps it shown under the other panes
    /// (``PaneCommitMotion/keepUnder(_:on:scrollBases:duration:)``).
    var hidesRing: Bool { isHidden || layer?.zPosition == PaneCommitMotion.underZ }
}
