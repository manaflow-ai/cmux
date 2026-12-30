public import AppKit
public import CmuxNextDesignTokens

/// The tab drop outline's look, shared by every surface that previews a
/// drop (the layout overlay, the sidebar). Debug Settings tunables.
public nonisolated struct DropOutlineTunables {
    public nonisolated init() {}
    public static let width = Tunable<CGFloat>.number(
        "drop.overlay.outline.width", .dropOverlay, "Outline: width", help: "Width of the border around the drop rect.",
        default: 2, range: 0.5...8, step: 0.25, unit: .points, code: "DropOutlineTunables.width")
    public static let color = Tunable<TunableColor>.color(
        "drop.overlay.outline.color", .dropOverlay, "Outline: color", help: "Theme color of the outline (the accent; no blue).",
        default: .focusRing, code: "DropOutlineTunables.color")

    /// Classic cmux fills the drop rect with the accent at 0.25 under the
    /// 2 pt accent border (pane-drop-targets DESIGN.md). Surfaces that ask
    /// for a fill (the layout overlay) use this; the sidebar ring stays
    /// border-only.
    public static let fillOpacity = Tunable<CGFloat>.number(
        "drop.overlay.outline.fillOpacity", .dropOverlay, "Outline: fill", help: "Opacity of the outline color inside the drop rect (0: border only).",
        default: 0.25, range: 0...1, step: 0.05, unit: .fraction, code: "DropOutlineTunables.fillOpacity")

    public static var all: [TunableDescriptor] { [width.descriptor, color.descriptor, fillOpacity.descriptor] }
}

/// A rounded border exactly inside a drop rect (tab-dnd, Lawrence
/// 2026-10-04: "id rather just draw the border around where it will be
/// dropped"), with an optional fill of the same color (`fillOpacity`; the
/// layout overlay asks for classic's 0.25). It moves between rects with a Core Animation spring
/// (`Motion.set`): the compositor draws every frame and the main thread
/// runs no frame clock. Reduce Motion snaps. Add `layer` to a flipped,
/// layer-backed view; rects are in that view's coordinates.
@MainActor
public final class DropOutlineRing {
    public let layer = CALayer()
    /// The rect the ring is at or heading to; nil while hidden.
    public private(set) var rect: CGRect?
    public private(set) var isRefused = false
    /// Opacity of the ring color filling the rect (0: no fill).
    struct AppliedTheme: Equatable {
        let border: CGColor
        let background: CGColor?
    }

    public private(set) var fillOpacity: CGFloat = 0
    private(set) var appliedTheme: AppliedTheme?

    private static let ringActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "opacity": NSNull(),
        "borderColor": NSNull(), "borderWidth": NSNull(),
    ]

    public init() {
        layer.actions = Self.ringActions
        layer.backgroundColor = nil
        layer.opacity = 0
    }

    /// Moves the ring to `rect` (growing in from `appearInset` of its size
    /// when hidden). `refused` draws it in the danger color.
    public func show(_ rect: CGRect, cornerRadius: CGFloat, refused: Bool = false, animated: Bool,
                     spring: MotionSpring = .track, appearInset: CGFloat = 0.03, fillOpacity: CGFloat = 0) {
        let borderWidth = DropOutlineTunables.width.value
        if layer.borderWidth != borderWidth {
            Motion.withoutAnimation { layer.borderWidth = borderWidth }
        }
        if refused != isRefused || self.rect == nil || fillOpacity != self.fillOpacity {
            isRefused = refused
            self.fillOpacity = fillOpacity
            applyTheme()
        }
        guard self.rect != rect else { return }
        let shownOpacity = (Motion.presentationValue(layer, "opacity") as? NSNumber)?.floatValue ?? layer.opacity
        let appearing = self.rect == nil && shownOpacity <= 0.001
        let start = appearing ? rect.insetBy(dx: rect.width * appearInset, dy: rect.height * appearInset) : nil
        place(rect, cornerRadius, from: start, animated: animated, spring)
        if appearing || layer.opacity < 1 {
            if animated { Motion.panes.set(layer, "opacity", to: NSNumber(value: 1), fade: .fadeIn) } else { setNow("opacity", NSNumber(value: 1)) }
        } else if !animated {
            setNow("opacity", NSNumber(value: 1))
        }
        self.rect = rect
    }

    /// Fades the ring out where it shows now, or removes it at once. A ring already fading out still goes at once
    /// on an unanimated hide (a drop or a cancel after a refused target).
    public func hide(animated: Bool) {
        guard rect != nil else {
            if !animated, layer.opacity != 0 || layer.animation(forKey: "opacity") != nil {
                setNow("opacity", NSNumber(value: 0))
            }
            return
        }
        rect = nil
        guard animated else { return setNow("opacity", NSNumber(value: 0)) }
        // A show just before this hide (a target the App refuses) moved the ring's springs there: it would slide onto
        // that target while it fades. It stops where it shows and fades in place.
        for key in ["bounds", "position", "cornerRadius"] {
            if let shown = Motion.presentationValue(layer, key) { setNow(key, shown) }
        }
        Motion.panes.set(layer, "opacity", to: NSNumber(value: 0), fade: .fadeOut)
    }

    /// Re-reads the colors; call inside the host view's theme scope.
    public func applyTheme() {
        let color = isRefused ? Palette.danger : Palette.tunable(DropOutlineTunables.color.value)
        let border = color.cgColor
        let background = fillOpacity > 0 ? color.withAlphaComponent(color.alphaComponent * fillOpacity).cgColor : nil
        let next = AppliedTheme(border: border, background: background)
        if appliedTheme == next, layer.borderColor == border, layer.backgroundColor == background { return }
        Motion.withoutAnimation {
            if layer.borderColor != border { layer.borderColor = border }
            if layer.backgroundColor != background { layer.backgroundColor = background }
        }
        appliedTheme = next
    }

    private static func geometry(for rect: CGRect, radius: CGFloat) -> (bounds: NSValue, position: NSValue, corner: NSNumber) {
        (NSValue(rect: CGRect(origin: .zero, size: rect.size)),
         NSValue(point: CGPoint(x: rect.midX, y: rect.midY)),
         NSNumber(value: Double(max(0, min(radius, min(rect.width, rect.height) / 2)))))
    }

    private func place(_ rect: CGRect, _ radius: CGFloat, from startRect: CGRect? = nil, animated: Bool, _ spring: MotionSpring) {
        let target = Self.geometry(for: rect, radius: radius)
        guard animated else {
            setNow("bounds", target.bounds)
            setNow("position", target.position)
            setNow("cornerRadius", target.corner)
            return
        }
        let start = startRect.map { Self.geometry(for: $0, radius: radius) }
        Motion.panes.set(layer, "bounds", to: target.bounds, spring: spring, from: start?.bounds)
        Motion.panes.set(layer, "position", to: target.position, spring: spring, from: start?.position)
        Motion.panes.set(layer, "cornerRadius", to: target.corner, spring: spring, from: start?.corner)
    }

    private func setNow(_ keyPath: String, _ value: Any) {
        layer.removeAnimation(forKey: keyPath)
        Motion.withoutAnimation { layer.setValue(value, forKeyPath: keyPath) }
    }
}
