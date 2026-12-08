import AppKit
import CmuxNextDesign
import QuartzCore

// The chip under the current space's dot.
extension ProfileBarView {
    /// The current space's chip in this bar: its slot inset like the hover
    /// chip. Nil when no current space is drawn.
    var indicatorRect: NSRect? {
        guard let active = activeIndex, dotIsDrawn(at: active) else { return nil }
        let rects = slotRects()
        guard rects.indices.contains(active) else { return nil }
        if let cache = chipCache, cache.slot == rects[active] { return cache.rect }
        let rect = ProfileBarLogic.chipRect(slot: rects[active], inset: Metrics.space1)
        chipCache = (rects[active], rect)
        return rect
    }

    // theme-scoped: indicator.draw runs inside the bar's theme scope
    func drawIndicator() {
        performWithTheme {
            Palette.selectionFill.setFill()
            let radius = SidebarStyle.rowCornerRadius
            NSBezierPath(roundedRect: indicator.bounds, xRadius: radius, yRadius: radius).fill()
        }
    }

    /// Moves the chip to the current space; a switch slides it (Reduce
    /// Motion and speed "off" snap, `Motion.set`).
    func placeIndicator(animated: Bool) {
        // The dots are layers of their own while one is dragged: the current one carries the chip.
        if dotDrag != nil {
            indicator.isHidden = true
            return
        }
        // A switch not yet shown (`refresh` slides it): a relayout first
        // would snap the chip to the new space and leave nothing to slide.
        if !animated, shownActive != nil, model.activeProfileID != shownActive, !indicator.isHidden { return }
        guard let rect = indicatorRect?.offsetBy(dx: pagingShift, dy: 0) else {
            indicator.isHidden = true
            return
        }
        let wasHidden = indicator.isHidden
        indicator.isHidden = false
        guard animated, !wasHidden, let layer = indicator.layer, indicator.frame.size == rect.size else {
            // A resize or relayout lands at once; a slide still running
            // toward the same rect keeps going.
            if indicator.frame != rect {
                indicator.layer?.removeAnimation(forKey: "position")
                indicator.layer?.removeAnimation(forKey: PagingChip.key)
                indicator.frame = rect
                indicator.needsDisplay = true
            }
            return
        }
        // Already there (a swipe's switch: the chip glides with the rows): a new spring would drop its speed mid-glide.
        if indicator.frame == rect { return }
        // On the rows' switch spring, so the chip and the rows land together (it settled in 0.15 s, the rows in 0.44 s).
        let from = (Motion.presentationValue(layer, "position.x") as? NSNumber).map { CGFloat($0.doubleValue) } ?? layer.position.x
        layer.removeAnimation(forKey: "position")
        layer.removeAnimation(forKey: PagingChip.key)
        Motion.sidebar.transaction(nil) { indicator.frame = rect }
        guard Motion.sidebar.animatesMovement(in: window), from != layer.position.x else { return }
        layer.add(SidebarSpacePaging.glideAnimation(.init(response: SidebarSpacePaging.switchResponse), "position.x",
                                                    from: from, to: layer.position.x), forKey: PagingChip.key)
    }
}
