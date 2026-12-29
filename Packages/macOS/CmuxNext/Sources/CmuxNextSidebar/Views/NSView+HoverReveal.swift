import AppKit
import CmuxNextDesign
import QuartzCore

/// The sidebar's one hover-reveal (Leo 2026-10-13, cosmic-gray): a hover
/// control (a row's x, menu button, pin, tab chevron and the unread badge they
/// replace; the Now Playing card's x) reveals in its own slot with the
/// `.hover` fade and clears with the same short transition, instant under
/// Reduce Motion (the token's duration is 0 there). The marks it covers stay
/// in place, so nothing moves or resizes. Layouts that hover did not cause
/// (reloads, recycling, theme) apply at once.
extension NSView {
    /// Shows or hides `view` in its slot, fading with `token` when `fades`
    /// (opacity only). A control fading in takes clicks at once (its alpha is
    /// already 1; only what is drawn fades). A control fading out keeps its
    /// frame and takes no clicks (`hitTest` skips clear buttons); it hides
    /// once the fade ends, unless it came back.
    /// `onHidden` runs once the view is hidden: at once, or when its fade out ends.
    func setHoverShown(_ view: NSView, _ shown: Bool, fades requested: Bool, token: MotionFade = .hover,
                       onHidden: (@MainActor () -> Void)? = nil) {
        // An instant token (Reduce Motion, animations off) shows or hides at once, not after a 0 s fade.
        let fades = requested && Motion.sidebar.duration(token) > 0
        let appears = shown && view.isHidden
        if appears {
            view.alphaValue = fades ? 0 : 1
            view.isHidden = false
        }
        // Hidden, or already fading out while this call also requests a fade.
        if !shown {
            if view.isHidden { onHidden?(); return }
            if fades, view.alphaValue == 0 { return }
        }
        guard fades else {
            if view.layer?.animation(forKey: "opacity") != nil { view.layer?.removeAnimation(forKey: "opacity") }
            if !shown { view.isHidden = true; onHidden?() }
            if shown, view.alphaValue != 1 { fadeOpacity(view, to: 1, fades: false) }
            return
        }
        CATransaction.begin()
        if !shown {
            CATransaction.setCompletionBlock { [weak view] in // main-proof: CATransaction.h: the completion block is called on the main thread
                MainActor.assumeIsolated {
                    if let view, !view.isHidden, view.alphaValue == 0, view.layer?.animation(forKey: "opacity") == nil {
                        view.isHidden = true
                        onHidden?()
                    }
                }
            }
        }
        fadeOpacity(view, to: shown ? 1 : 0, fades: true, from: appears ? 0 : nil, token: token)
        CATransaction.commit()
    }

    /// Shows or hides a trailing slot (`SidebarRevealSlotView`) at `frame`: it fades as
    /// `setHoverShown` does and its width collapses to nothing at its trailing edge (grows from it
    /// on the way in), so the mark leaves no hole and arrives without a jump. A shown slot that
    /// moves (the + and more arriving beside it) slides there with the same token. Instant under
    /// Reduce Motion. While it fades out it keeps `frame`'s place; `onHidden` runs once it is hidden.
    func setHoverSlotShown(_ slot: SidebarRevealSlotView, _ shown: Bool, frame: CGRect, fades requested: Bool,
                           token: MotionFade = .hoverReveal, onHidden: (@MainActor () -> Void)? = nil) {
        let fades = requested && Motion.sidebar.duration(token) > 0
        let wasShown = !slot.isHidden && slot.alphaValue > 0
        let activeBounds = slot.layer.flatMap { $0.animation(forKey: "bounds") != nil ? (Motion.presentationValue($0, "bounds") as? NSValue)?.rectValue : nil }
        let activePosition = slot.layer.flatMap { $0.animation(forKey: "position") != nil ? (Motion.presentationValue($0, "position") as? NSValue)?.pointValue : nil }
        let before = slot.layer.flatMap { (Motion.presentationValue($0, "position") as? NSValue)?.pointValue }
        if shown || !wasShown, slot.frame != frame { slot.frame = frame }
        let full = CGRect(origin: .zero, size: slot.frame.size)
        // The collapse leaves the layer's model narrow and shifted; compute resting geometry from
        // `slot.frame` so a same-frame mid-collapse interruption never captures the collapsed layer state.
        let rest = slot.layer.map { (full, CGPoint(x: slot.frame.minX + full.width * $0.anchorPoint.x, y: $0.position.y)) }
        setHoverShown(slot, shown, fades: fades, token: token) { [weak slot] in
            if let layer = slot?.layer, let rest {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.removeAnimation(forKey: "bounds")
                layer.removeAnimation(forKey: "position")
                layer.bounds = rest.0
                layer.position = rest.1
                CATransaction.commit()
            }
            onHidden?()
        }
        guard let layer = slot.layer else { return }
        guard fades else {
            let hasBoundsAnim = layer.animation(forKey: "bounds") != nil
            let hasPosAnim = layer.animation(forKey: "position") != nil
            let needsGeometry = rest.map { layer.bounds != $0.0 || layer.position != $0.1 } ?? false
            guard hasBoundsAnim || hasPosAnim || needsGeometry else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if hasBoundsAnim { layer.removeAnimation(forKey: "bounds") }
            if hasPosAnim { layer.removeAnimation(forKey: "position") }
            if let rest {
                if layer.bounds != rest.0 { layer.bounds = rest.0 }
                if layer.position != rest.1 { layer.position = rest.1 }
            }
            CATransaction.commit()
            return
        }
        let restPosition = rest?.1 ?? layer.position
        // Collapsed: no width, its one edge on the slot's trailing edge.
        let collapsed = CGRect(x: full.width, y: 0, width: 0, height: full.height)
        let shift = CGPoint(x: restPosition.x + full.width, y: restPosition.y)
        if shown, !wasShown {
            Motion.sidebar.set(layer, "bounds", to: NSValue(rect: full), movementFade: token, from: NSValue(rect: activeBounds ?? collapsed))
            Motion.sidebar.set(layer, "position", to: NSValue(point: restPosition), movementFade: token, from: NSValue(point: activePosition ?? shift))
        } else if !shown, wasShown {
            Motion.sidebar.set(layer, "bounds", to: NSValue(rect: collapsed), movementFade: token, from: NSValue(rect: activeBounds ?? full))
            Motion.sidebar.set(layer, "position", to: NSValue(point: shift), movementFade: token, from: NSValue(point: activePosition ?? restPosition))
        } else if shown, let before, before != restPosition {
            Motion.sidebar.set(layer, "position", to: NSValue(point: restPosition), movementFade: token, from: NSValue(point: before))
        }
    }

    /// Sets `view`'s alpha, fading when `fades` from `from` or else from what
    /// is on screen, so a reversal mid-fade never jumps.
    func fadeOpacity(_ view: NSView, to alpha: CGFloat, fades: Bool, from: CGFloat? = nil, token: MotionFade = .hover) {
        guard view.alphaValue != alpha || from != nil else { return }
        let shown = from.map { Float($0) } ?? view.layer.map { (Motion.presentationValue($0, "opacity") as? NSNumber)?.floatValue ?? $0.opacity }
        view.alphaValue = alpha
        guard let layer = view.layer else { return }
        guard fades, let shown else { return layer.removeAnimation(forKey: "opacity") }
        Motion.sidebar.set(layer, "opacity", to: Float(alpha), fade: token, from: shown)
    }
}

extension SidebarRowView {
    /// Shows or clears a hover control by paint only (HOVER COMMIT; Chrome's model: a hover changes style, never the
    /// tree). The control's first show unhides it; from then on it stays in the view tree, unhidden, and a hover only
    /// sets its layer's opacity, fading with `token` when `fades` (instant under Reduce Motion). An `isHidden` flip in
    /// every crossing made AppKit rebuild the window's layer tree, walk the window for its default button and repaint
    /// the control (its `viewDidHide`) in the frame's commit: the sweep stalls of steps f105684e and 909bfc85.
    /// A clear control takes no click (`SidebarRowView.hitTest` skips clear buttons), answers accessibility as a hidden
    /// one (`SidebarRowView.hoverPaintedControls`: no child, a layout change posted as it clears or shows) and
    /// shows no tooltip (`TooltipPresenter`). A control that never showed stays hidden.
    func setHoverPainted(_ view: NSView, _ shown: Bool, fades requested: Bool, token: MotionFade = .hover) {
        let reached = !view.isHidden && view.alphaValue > 0
        let appears = shown && view.isHidden
        if appears {
            view.alphaValue = 0
            view.isHidden = false
        }
        guard !view.isHidden else { return }
        let drawn = shown && view.alphaValue == 0
        let fades = requested && Motion.sidebar.duration(token) > 0
        fadeOpacity(view, to: shown ? 1 : 0, fades: fades, from: appears && fades ? 0 : nil, token: token)
        // A pointer already on it (the next row's x as the pointer moves down the column) gets its tooltip.
        if drawn { view.themedToolTipDrawn() }
        if reached != (view.alphaValue > 0) { hoverControlReachChanged(view) }
    }
}

extension NSView {
    /// No two icons in a row (this view) share a box, at any width, hovered or not (Leo 2026-11-22: "this too. overlapping
    /// icons. over 24 hours ago."). The row's last layout pass: `keep` (the controls a person points at: the ✕, the ⋮,
    /// the pin, a tree chevron, the speaker), then `marks` (the dots, spinners, counts and chips), in priority order.
    /// Every drawn mark whose box meets an icon drawn before it clears (alpha 0) until the next layout, which shows
    /// it again by its own rules; a kept control never clears. Half a point of each edge is ignored, so icons that
    /// only touch do not count. Returns the marks it cleared.
    @discardableResult
    func clearMarksMeetingIcons(keep: [NSView?], marks: [NSView?], fades: Bool) -> [NSView] {
        var taken: [CGRect] = []
        taken.reserveCapacity(keep.count + marks.count)
        for view in keep {
            if let view, let box = drawnIconBox(view) { taken.append(box) }
        }
        var cleared: [NSView] = []
        for case let mark? in marks {
            guard let box = drawnIconBox(mark) else { continue }
            if taken.contains(where: { $0.intersects(box) }) {
                fadeOpacity(mark, to: 0, fades: fades)
                cleared.append(mark)
            } else {
                taken.append(box)
            }
        }
        return cleared
    }

    /// `view`'s box in this row's coordinates, less half a point each side, while it draws; nil when it does not.
    func drawnIconBox(_ view: NSView) -> CGRect? {
        guard !view.isHidden, view.alphaValue > 0.01, view.frame.width > 0, view.frame.height > 0 else { return nil }
        let box = view.superview === self ? view.frame : convert(view.bounds, from: view)
        return box.insetBy(dx: 0.5, dy: 0.5)
    }
}
