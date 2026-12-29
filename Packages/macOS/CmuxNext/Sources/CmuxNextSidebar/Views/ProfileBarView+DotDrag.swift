import AppKit
import CmuxNextDesign

// Space dot drag reorder (unimplemented audit row 14): a dot pressed and dragged lifts and
// follows the pointer along the strip; the other dots spring to the order a drop would give
// (the sidebar's one drag feel, `MotionSpring.selection`); a release over the footer band moves
// the space with the same reorder as the space menu's Move Left / Move Right
// (`SidebarIntent.reorderProfile`, `move-profile`). A release off the band moves nothing: the
// dots spring back. A release outside the window opens the space in a new window
// (`SidebarIntent.openProfileInNewWindow`, Open Space in New Window; spaces-overhaul-DESIGN.md rule 4)
// and the dots spring back: the space stays in this window's strip. The press showed the dragged space
// in this window (`switchOnPress`); a tear-off gives the window back the space it showed before the
// press, so the new window takes the space's workspaces. A press that does not move past the drag
// threshold stays a press.
extension ProfileBarView {
    /// The spaces in the order the strip shows during a dot drag; nil while no dot is dragged.
    var previewOrder: [ProfileKey]? {
        dotDrag.map { ProfileBarDotDrag.order(model.profiles.map(\.id), moving: $0.from, to: $0.target) }
    }

    /// The pressed dot follows `point` (bar coordinates) once the press moved past the threshold.
    func dragDot(to point: NSPoint) {
        if dotDrag == nil || dotDrag?.landing == true {
            guard let pressed, let start = pressPoint, model.profiles.indices.contains(pressed), model.profiles.count > 1,
                  dotIsDrawn(at: pressed), SidebarPress.movedPastThreshold(from: start, to: point) else { return }
            if let landing = dotDrag { endDotDrag(landing) }
            beginDotDrag(pressed, at: start)
        }
        guard let drag = dotDrag, !drag.landing else { return }
        let rects = slotRects()
        let centers = rects.dropLast().map(\.midX)
        // The dot follows the pointer between the first and last drawn dots: never off the bar, under the "+" or
        // into the leading inset (#32981).
        let drawn = drawnDotIndices(in: rects)
        guard let first = drawn.first.map({ centers[$0] }), let last = drawn.last.map({ centers[$0] }) else { return }
        let x = min(max(point.x - drag.grab, first), last)
        guard let dragged = drag.dots[drag.from] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dragged.removeAnimation(forKey: "position")
        dragged.position = CGPoint(x: x, y: bounds.midY)
        CATransaction.commit()
        drag.overBand = footerBand(contains: point)
        drag.outsideWindow = outsideWindow(point)
        let target = drag.overBand ? ProfileBarLogic.dropPosition(from: drag.from, x: Double(x), centers: centers.map { Double($0) }) : drag.from
        guard target != drag.target else { return }
        drag.target = target
        placeDots(drag, includingDragged: false)
    }

    /// The release of a dot drag: drops it (true), or false when no dot was dragged (a click).
    func dropDot() -> Bool {
        guard let drag = dotDrag else { return false }
        if drag.landing {
            guard pressPoint != nil else { return true }
            endDotDrag(drag)
            return false
        }
        drag.landing = true
        // A daemon update can remove or reorder Spaces while the pointer is down.
        // The layer indices still refer to the order at the start of the drag.
        guard model.profiles.lazy.map(\.id).elementsEqual(drag.profileIDs) else {
            endDotDrag(drag)
            return true
        }
        if drag.outsideWindow {
            // The new window takes the space's workspaces that no window showing the space lists. The press
            // showed the space here, so this window goes back to its own space first: the workspaces move out
            // and this window stays where it was, as a tear-off left it before a press switched. A window that
            // shows another space by now (a key or an agent switched it during the drag) is not on the torn-off
            // space: that later switch is not the press's to take back.
            let torn = drag.profileIDs[drag.from]
            if let pressOrigin, model.activeProfileID == torn, model.profiles.contains(where: { $0.id == pressOrigin }) { model.send(.switchProfile(pressOrigin)) }
            model.send(.openProfileInNewWindow(torn))
        }
        if !drag.overBand || drag.outsideWindow { drag.target = drag.from }
        // The insertion index of `move-profile` (an index before removal), as Move Right/Left send it.
        if let insertion = ProfileBarLogic.moveInsertion(from: drag.from, to: drag.target, count: model.profiles.count) {
            model.send(.reorderProfile(drag.profileIDs[drag.from], index: insertion))
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in self?.endDotDrag(drag) }
        placeDots(drag, includingDragged: true)
        if let dragged = drag.dots[drag.from] {
            Motion.sidebar.set(dragged, "transform.scale", to: NSNumber(value: 1), spring: .selection)
        }
        CATransaction.commit()
        return true
    }

    /// Whether `point` (bar coordinates) is outside the window's content.
    private func outsideWindow(_ point: NSPoint) -> Bool {
        guard let content = window?.contentView else { return false }
        return !content.bounds.contains(content.convert(point, from: self))
    }

    private func beginDotDrag(_ index: Int, at start: NSPoint) {
        endStripChange() // the drag's own dot layers take over
        guard let host = layer else { return }
        let rects = slotRects()
        let strip = strip
        let scale = window?.backingScaleFactor ?? WindowlessScale.current ?? 2
        let container = CALayer()
        container.frame = bounds
        // The dots stay inside the strip's drawn range: a dot sliding past the "+" or the bar's edges is cut there,
        // never painted over the "+", the search button or the avatar (#32981). The dragged dot's lift stays whole.
        let range = visibleDotRange(plus: rects[model.profiles.count]), mask = CALayer()
        mask.backgroundColor = CGColor(gray: 0, alpha: 1) // colour-allow: a mask layer, never drawn: only its alpha clips
        mask.frame = CGRect(x: range.lowerBound, y: bounds.minY - bounds.height, width: range.upperBound - range.lowerBound, height: bounds.height * 3)
        container.mask = mask
        let dots = Dictionary(uniqueKeysWithValues: drawnDotIndices(in: rects).map { offset -> (Int, CALayer) in
            let profile = model.profiles[offset]
            let active = profile.id == model.activeProfileID
            let slot = rects[offset]
            // The current space's dot carries its chip (the bar's own chip hides while the dots move).
            let image = performWithTheme {
                Self.render(slot.size, scale: scale) { rect in
                    if active {
                        Palette.selectionFill.setFill()
                        let chip = ProfileBarLogic.chipRect(slot: rect, inset: Metrics.space1)
                        NSBezierPath(roundedRect: chip, xRadius: SidebarStyle.rowCornerRadius, yRadius: SidebarStyle.rowCornerRadius).fill()
                    }
                    draw(profile: profile, in: rect, active: active, hovered: false, compact: strip.compact && !active)
                    // Its window mark rides with it: a ringed space keeps its ring while the dots move.
                    drawWindowMark(for: profile, in: rect, compact: strip.compact && !active)
                }
            }
            let dot = CALayer()
            dot.contentsScale = scale
            dot.contents = image
            dot.frame = slot
            container.addSublayer(dot)
            return (offset, dot)
        })
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.addSublayer(container)
        marks.isHidden = true
        indicator.isHidden = true
        CATransaction.commit()
        let drag = ProfileBarDotDrag(from: index, profileIDs: model.profiles.map(\.id), grab: start.x - rects[index].midX, container: container, dots: dots)
        dotDrag = drag
        setHovered(nil)
        setPressed(nil)
        // The dragged dot lifts.
        if let dragged = drag.dots[index] {
            dragged.zPosition = 1
            Motion.sidebar.set(dragged, "transform.scale", to: NSNumber(value: 1.15), spring: .selection)
        }
    }

    /// Springs every dot but the dragged one (and it too when `includingDragged`) to its slot in the drop's order.
    private func placeDots(_ drag: ProfileBarDotDrag, includingDragged: Bool) {
        let rects = slotRects()
        let order = ProfileBarDotDrag.order(Array(model.profiles.indices), moving: drag.from, to: drag.target)
        for (position, index) in order.enumerated() where includingDragged || index != drag.from {
            guard let dot = drag.dots[index] else { continue }
            Motion.sidebar.set(dot, "position", to: NSValue(point: CGPoint(x: rects[position].midX, y: bounds.midY)), spring: .selection)
        }
    }

    /// The dots landed: the bar draws its marks (in the new order once the reorder applied) and its chip again.
    private func endDotDrag(_ drag: ProfileBarDotDrag) {
        guard dotDrag === drag else { return }
        dotDrag = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        drag.container.removeFromSuperlayer()
        marks.isHidden = false
        CATransaction.commit()
        refresh()
    }

    /// `draw` rendered at `scale` into an image `size` big, in flipped coordinates like the bar's.
    static func render(_ size: NSSize, scale: CGFloat, _ draw: (NSRect) -> Void) -> CGImage? {
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: DotDragColorSpace.rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        draw(NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// Whether `point` (bar coordinates) is over the footer band the bar sits in (its superview,
    /// the sidebar's footer row), with a little slack above and below.
    func footerBand(contains point: NSPoint) -> Bool {
        let band = superview.map { convert($0.bounds, from: $0) }.map { $0.union(bounds) } ?? bounds
        return band.insetBy(dx: 0, dy: -Metrics.space2).contains(point)
    }
}

private enum DotDragColorSpace {
    nonisolated static let rgb = CGColorSpaceCreateDeviceRGB()
}
