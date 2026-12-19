import AppKit
import CmuxNextDesign
import QuartzCore

/// Result of ``PaneToolbarFoldPlanner``: every foldable button is either 100% full-size or 100% folded into `•••`,
/// never left half-shrunk or half-faded at rest (Leo 2026-12-18, Option #1).
struct PaneToolbarFoldPlan: Equatable {
    /// Indices into `buttons + nativeButtons` that are folded away.
    var folded: Set<Int> = []
    /// Total width of the remaining full-size visible buttons, gaps, and Exit Zoom's slot (excluding trailing gap).
    var drawnWidth: CGFloat = 0
}

/// Pure discrete visibility-breakpoint planner for ``PaneToolbarView`` (Leo 2026-12-18, Option #1).
/// Folding happens immediately when a button no longer fits at full width; unfolding requires clearing a small
/// hysteresis band so dragging a split-pane divider back and forth along a threshold never jitters or flickers.
enum PaneToolbarFoldPlanner {
    /// Hysteresis band (in points) required to unfold a folded button after shrinking past its breakpoint.
    static let hysteresis: CGFloat = 10

    /// Exact drawn width (gaps and Exit Zoom's `fixed` slot included, trailing gap excluded) when `folded` indices are
    /// omitted from `widths`.
    static func drawnWidth(widths: [CGFloat], folded: Set<Int>, gap: CGFloat, fixed: CGFloat) -> CGFloat {
        var total: CGFloat = 0
        var visibleCount = 0
        for (index, width) in widths.enumerated() where !folded.contains(index) {
            total += width
            visibleCount += 1
        }
        guard visibleCount > 0 else {
            return max(0, fixed - gap)
        }
        return fixed + total + CGFloat(visibleCount - 1) * gap
    }

    /// Computes which buttons fold in `order` so every remaining button fits `room` points at 100% full width.
    static func plan(
        widths: [CGFloat],
        order: [Int],
        gap: CGFloat,
        fixed: CGFloat,
        room: CGFloat,
        previouslyFolded: Int = 0,
        hysteresis: CGFloat = 0
    ) -> PaneToolbarFoldPlan {
        let budget = max(0, room)
        let band = max(0, hysteresis)
        let prev = min(max(0, previouslyFolded), order.count)

        var foldedAtStep: [Set<Int>] = [[]]
        var widthAtStep: [CGFloat] = [drawnWidth(widths: widths, folded: [], gap: gap, fixed: fixed)]
        foldedAtStep.reserveCapacity(order.count + 1)
        widthAtStep.reserveCapacity(order.count + 1)

        var runningFolded: Set<Int> = []
        for index in order {
            runningFolded.insert(index)
            foldedAtStep.append(runningFolded)
            widthAtStep.append(drawnWidth(widths: widths, folded: runningFolded, gap: gap, fixed: fixed))
        }

        var required = order.count
        for step in 0...order.count where widthAtStep[step] <= budget {
            required = step
            break
        }

        let chosen: Int
        if required >= prev || band == 0 {
            chosen = required
        } else {
            var step = prev
            while step > required, widthAtStep[step - 1] + band <= budget {
                step -= 1
            }
            chosen = step
        }
        return PaneToolbarFoldPlan(folded: foldedAtStep[chosen], drawnWidth: widthAtStep[chosen])
    }
}

/// Hysteresis state and smooth threshold-crossing animation (`scale 1 <-> 0.75`, `opacity 1 <-> 0`, sibling slide) for
/// ``PaneToolbarView``. All motion goes through `Motion.tabs` so Reduce Motion and `ui.animationSpeed` are obeyed.
final class PaneToolbarFoldAnimator {
    struct Placement {
        let trailingOffset: CGFloat
        let frame: NSRect
        let alpha: CGFloat
    }

    /// Scale used at the collapsed end of a threshold transition (matches Option #1: `1 <-> 0.75`).
    static let collapsedScale: CGFloat = 0.75

    private(set) var foldedCount = 0
    private var fittedHint: (width: CGFloat, foldedCount: Int)?
    private var lastSignature: [String] = []
    private var lastZoomed = false
    private var hasLaidOut = false
    private var previousPlacements: [String: Placement] = [:]
    private(set) var exitGhosts: [String: CALayer] = [:]

    func syncButtons(keys: [String], zoomed: Bool, maxFoldable: Int) {
        if keys != lastSignature || zoomed != lastZoomed {
            foldedCount = 0
            fittedHint = nil
            hasLaidOut = false
            previousPlacements = [:]
            clearExitGhosts()
            lastSignature = keys
            lastZoomed = zoomed
        } else {
            foldedCount = min(foldedCount, maxFoldable)
            clearExitGhosts()
        }
    }

    func recordFit(width: CGFloat, foldedCount: Int) {
        fittedHint = (width: width, foldedCount: foldedCount)
    }

    func planForLayout(
        boundsWidth: CGFloat,
        trailingGap: CGFloat,
        widths: [CGFloat],
        order: [Int],
        gap: CGFloat,
        fixed: CGFloat
    ) -> PaneToolbarFoldPlan {
        let room = boundsWidth - trailingGap
        let hint = fittedHint
        fittedHint = nil
        if let hint, abs(boundsWidth - hint.width) <= 1 {
            return PaneToolbarFoldPlanner.plan(widths: widths, order: order, gap: gap, fixed: fixed, room: room,
                                               previouslyFolded: hint.foldedCount, hysteresis: 0)
        }
        return PaneToolbarFoldPlanner.plan(widths: widths, order: order, gap: gap, fixed: fixed, room: room,
                                           previouslyFolded: foldedCount, hysteresis: PaneToolbarFoldPlanner.hysteresis)
    }

    func captureExitingSnapshots(
        in host: NSView,
        keys: [String],
        buttons: [TitlebarBandButton],
        folded: Set<Int>
    ) -> [String: CGImage] {
        guard hasLaidOut, folded.count != foldedCount, host.window != nil, Motion.canAnimate(in: host),
              Motion.tabs.animatesFades || Motion.tabs.animatesMovement(in: host.window) else { return [:] }
        var snapshots: [String: CGImage] = [:]
        for index in buttons.indices where folded.contains(index) {
            let key = keys[index]
            let button = buttons[index]
            guard previousPlacements[key] != nil, !button.isHidden,
                  button.bounds.width >= 1, button.bounds.height >= 1,
                  let rep = button.bitmapImageRepForCachingDisplay(in: button.bounds) else { continue }
            button.cacheDisplay(in: button.bounds, to: rep)
            if let image = rep.cgImage { snapshots[key] = image }
        }
        return snapshots
    }

    func finishLayout(
        in host: NSView,
        boundsWidth: CGFloat,
        keys: [String],
        buttons: [TitlebarBandButton],
        glassSurfaces: [NSView],
        pinnedCount: Int,
        folded: Set<Int>,
        exitSnapshots: [String: CGImage]
    ) {
        let foldChanged = hasLaidOut && folded.count != foldedCount
        let canAnimate = foldChanged && host.window != nil && Motion.canAnimate(in: host)
        if canAnimate {
            animateTransitions(in: host, boundsWidth: boundsWidth, keys: keys, buttons: buttons,
                               glassSurfaces: glassSurfaces, pinnedCount: pinnedCount, exitSnapshots: exitSnapshots)
        }
        foldedCount = folded.count
        hasLaidOut = true
        var next: [String: Placement] = [:]
        next.reserveCapacity(buttons.count)
        for (index, button) in buttons.enumerated() where !button.isHidden {
            next[keys[index]] = Placement(trailingOffset: boundsWidth - button.frame.maxX,
                                          frame: button.frame, alpha: button.alphaValue)
        }
        previousPlacements = next
    }

    func clearExitGhosts() {
        for ghost in exitGhosts.values { ghost.removeFromSuperlayer() }
        exitGhosts.removeAll()
    }

    static func resetLayer(_ view: NSView) {
        guard let layer = view.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "transform")
        layer.removeAnimation(forKey: "opacity")
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    static func centeredScale(_ scale: CGFloat, in bounds: CGRect) -> CATransform3D {
        let cx = bounds.midX, cy = bounds.midY
        var transform = CATransform3DMakeTranslation(cx, cy, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        return CATransform3DTranslate(transform, -cx, -cy, 0)
    }

    private func animateTransitions(
        in host: NSView,
        boundsWidth: CGFloat,
        keys: [String],
        buttons: [TitlebarBandButton],
        glassSurfaces: [NSView],
        pinnedCount: Int,
        exitSnapshots: [String: CGImage]
    ) {
        let animatesMove = Motion.tabs.animatesMovement(in: host.window)
        let animatesFade = Motion.tabs.animatesFades
        guard animatesMove || animatesFade else { return }

        for (index, button) in buttons.enumerated() {
            let key = keys[index]
            let glass: NSView? = index >= pinnedCount && glassSurfaces.indices.contains(index - pinnedCount)
                ? glassSurfaces[index - pinnedCount] : nil
            if button.isHidden {
                guard let prev = previousPlacements[key], let image = exitSnapshots[key] else { continue }
                spawnExitGhost(key: key, image: image, previous: prev, boundsWidth: boundsWidth, in: host,
                               animatesMove: animatesMove)
                continue
            }
            if let prev = previousPlacements[key] {
                let deltaX = (boundsWidth - button.frame.maxX) - prev.trailingOffset
                if animatesMove, abs(deltaX) >= 0.5 {
                    let from = CATransform3DMakeTranslation(deltaX, 0, 0)
                    animateLayer(of: button, transformFrom: from, spring: .move)
                    if let glass { animateLayer(of: glass, transformFrom: from, spring: .move) }
                }
            } else {
                removeExitGhost(for: key)
                let scaleFrom = Self.centeredScale(Self.collapsedScale, in: button.bounds)
                animateEnter(of: button, scaleFrom: scaleFrom, targetAlpha: Float(button.alphaValue),
                             animatesMove: animatesMove)
                if let glass {
                    animateEnter(of: glass, scaleFrom: scaleFrom, targetAlpha: Float(glass.alphaValue),
                                 animatesMove: animatesMove)
                }
            }
        }
    }

    private func animateEnter(of view: NSView, scaleFrom: CATransform3D, targetAlpha: Float, animatesMove: Bool) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        Motion.tabs.set(layer, "opacity", to: targetAlpha, fade: .fadeIn, from: Float(0))
        if animatesMove {
            Motion.tabs.set(layer, "transform", to: CATransform3DIdentity, spring: .appear, from: scaleFrom)
        } else {
            Self.resetLayerTransform(layer)
        }
    }

    private func animateLayer(of view: NSView, transformFrom: CATransform3D, spring: MotionSpring) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        Motion.tabs.set(layer, "transform", to: CATransform3DIdentity, spring: spring, from: transformFrom)
    }

    private func spawnExitGhost(
        key: String,
        image: CGImage,
        previous: Placement,
        boundsWidth: CGFloat,
        in host: NSView,
        animatesMove: Bool
    ) {
        host.wantsLayer = true
        guard let hostLayer = host.layer else { return }
        removeExitGhost(for: key)
        let startX = boundsWidth - previous.trailingOffset - previous.frame.width
        let ghost = CALayer()
        ghost.frame = NSRect(x: startX, y: previous.frame.minY,
                             width: previous.frame.width, height: previous.frame.height)
        ghost.contents = image
        ghost.contentsScale = host.window?.backingScaleFactor ?? 2
        ghost.opacity = Float(previous.alpha)
        hostLayer.addSublayer(ghost)
        exitGhosts[key] = ghost

        Motion.tabs.set(ghost, "opacity", to: Float(0), fade: .fadeOut, from: Float(previous.alpha))
        if animatesMove {
            Motion.tabs.set(ghost, "transform", to: Self.centeredScale(Self.collapsedScale, in: ghost.bounds),
                            spring: .disappear, from: CATransform3DIdentity)
        }
        let token = ObjectIdentifier(ghost)
        let cleanup: @MainActor @Sendable () -> Void = { [weak self] in
            self?.removeExitGhost(for: key, matching: token)
        }
        if animatesMove {
            Motion.tabs.animate(.disappear, in: host, {}, completion: cleanup)
        } else {
            Motion.tabs.animate(.fadeOut, in: host, {}, completion: cleanup)
        }
    }

    private func removeExitGhost(for key: String) {
        exitGhosts.removeValue(forKey: key)?.removeFromSuperlayer()
    }

    private func removeExitGhost(for key: String, matching token: ObjectIdentifier) {
        guard let ghost = exitGhosts[key], ObjectIdentifier(ghost) == token else { return }
        ghost.removeFromSuperlayer()
        exitGhosts.removeValue(forKey: key)
    }

    private static func resetLayerTransform(_ layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "transform")
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
    }
}
