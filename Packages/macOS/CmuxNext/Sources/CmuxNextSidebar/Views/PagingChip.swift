import AppKit
import CmuxNextDesign
import QuartzCore

/// The chip and the dots' emphasis of a `ProfileBarView` while the sidebar's pages move (`SidebarSpacePaging`).
@MainActor enum PagingChip {
    /// The chip's glide while the pages move.
    static let key = "spacePaging.chip"
    /// The marks' crossfade to a release's end emphasis, in seconds: about the visible part of the rows' glide.
    static let emphasisFade: CFTimeInterval = 0.3

    /// The chip's shift for pages at `offset` and `fill` of a pull past the last space (`SpaceChipShift`).
    static func shift(_ bar: ProfileBarView, offset: CGFloat, fill: CGFloat) -> CGFloat {
        guard let active = bar.activeIndex else { return 0 }
        return SpaceChipShift.shift(offset: offset, fill: fill, active: active, centers: bar.slotRects().map(\.midX))
    }

    /// How close the chip is to dot `index` while a swipe moves it (1: on it, 0: a slot or more away); nil at rest.
    static func emphasis(_ bar: ProfileBarView, _ index: Int, rects: [NSRect]) -> CGFloat? {
        let shift = bar.pagingShift
        guard shift != 0, let active = bar.activeIndex, rects.indices.contains(active), rects.indices.contains(index),
              rects[index].width > 0 else { return nil }
        return max(0, 1 - abs(rects[active].midX + shift - rects[index].midX) / rects[index].width)
    }

    /// Moves the chip with the pages: at once, or by `animation` (from the x shown now to the new x, on `position.x`).
    static func move(_ bar: ProfileBarView, to shift: CGFloat, animation: ((_ from: CGFloat, _ to: CGFloat) -> CAAnimation)? = nil) {
        guard shift != bar.pagingShift || animation != nil else { return }
        bar.pagingShift = shift
        showEmphasis(bar, gliding: animation != nil)
        guard bar.dotDrag == nil, !bar.indicator.isHidden, let layer = bar.indicator.layer,
              let rect = bar.indicatorRect?.offsetBy(dx: shift, dy: 0) else { return bar.placeIndicator(animated: false) }
        let from = (Motion.presentationValue(layer, "position.x") as? NSNumber).map { CGFloat($0.doubleValue) } ?? layer.position.x
        layer.removeAnimation(forKey: "position")
        layer.removeAnimation(forKey: key)
        Motion.sidebar.transaction(nil) { bar.indicator.frame = rect }
        if let animation, from != layer.position.x { layer.add(animation(from, layer.position.x), forKey: key) }
    }

    /// The marks at the chip's emphasis: at once while the fingers move it, crossfading over a release's glide.
    /// Only when some space looks different as the current one (an uncolored dot or an icon: `dotAlpha`).
    private static func showEmphasis(_ bar: ProfileBarView, gliding: Bool) {
        let shows = bar.model.profiles.contains {
            ProfileBarView.dotAlpha($0, active: true, hovered: false) != ProfileBarView.dotAlpha($0, active: false, hovered: false)
        }
        guard shows, let layer = bar.marks.layer else { return }
        guard gliding, let old = layer.contents, Motion.sidebar.animatesMovement(in: bar.window) else { return bar.marks.needsDisplay = true }
        bar.marks.display()
        guard let new = layer.contents else { return }
        // motion: allow a contents crossfade has no implicit action on a view's layer; it runs with the rows' glide, on its curve.
        let fade = CABasicAnimation(keyPath: "contents")
        fade.fromValue = old
        fade.toValue = new
        fade.duration = emphasisFade
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1) // motion: allow see above
        layer.add(fade, forKey: "spacePaging.emphasis")
    }
}

extension ProfileSwipeTracker.Phase {
    /// The phase of a trackpad scroll `event`; nil for an event outside a gesture.
    init?(_ event: NSEvent) {
        if !event.momentumPhase.isEmpty { self = .momentum } else if event.phase.contains(.began) { self = .began }
        else if event.phase.contains(.changed) { self = .changed }
        else if event.phase.contains(.ended) || event.phase.contains(.cancelled) { self = .ended } else { return nil }
    }
}
