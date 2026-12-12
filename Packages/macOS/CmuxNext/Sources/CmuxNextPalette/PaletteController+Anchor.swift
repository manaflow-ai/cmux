public import AppKit

/// Anchors the palette directly adjacent to a control inside `anchorView` (such as the composer's
/// folder pill) instead of placing it at the top-centered command-palette slot.
public struct PaletteAnchorPlacement: Equatable, Sendable {
    public enum Side: Equatable, Sendable {
        /// Card's bottom edge sits `gap` points above the control's top edge.
        case above
        /// Card's top edge sits `gap` points below the control's bottom edge.
        case below
    }

    /// Control bounds in `anchorView` local coordinates.
    public var rectInView: CGRect
    public var side: Side
    /// Gap between the control and the visible card edge (excluding `PaletteLayout.shadowMargin`).
    public var gap: CGFloat

    public init(rectInView: CGRect, side: Side, gap: CGFloat = 6) {
        self.rectInView = rectInView
        self.side = side
        self.gap = gap
    }
}

extension PaletteController {
    /// The anchor view moved or changed size while the palette is open (its pane's layout): the palette follows it.
    public func anchorMoved() {
        guard isVisible, anchorView != nil, let panel else { return }
        let moved = frame(for: parentWindow, size: panel.frame.size)
        if moved != panel.frame { panel.setFrame(moved, display: true) }
    }

    /// Centered over the anchor view (``show(page:relativeTo:anchor:placement:)``) or else the parent window, the card's
    /// top where Yab's field puts it (``PaletteLayout/cardTop(in:card:)``), clamped to the visible screen.
    /// When ``anchorPlacement`` is set, places the card directly above or below that control instead.
    func frame(for parent: NSWindow?, size: CGSize) -> NSRect {
        let screen = parent?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
        if let placement = anchorPlacement, let control = controlRect(placement.rectInView, in: parent) {
            return Self.anchoredFrame(
                control: control,
                pane: anchorRect(in: parent),
                visible: visible,
                size: size,
                side: placement.side,
                gap: placement.gap,
                shadowMargin: PaletteLayout.shadowMargin
            )
        }
        let anchor = anchorRect(in: parent) ?? parent?.frame ?? visible
        let top = PaletteLayout.cardTop(in: anchor.height, card: size.height - 2 * PaletteLayout.shadowMargin)
        var origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.maxY - top - size.height + PaletteLayout.shadowMargin)
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        return NSRect(origin: origin, size: size)
    }

    /// Places the palette card directly above or below `control` (screen coordinates), aligned to `control.minX`,
    /// bounded within `pane` when the card fits inside it, and clamped to `visible`.
    static func anchoredFrame(
        control: NSRect,
        pane: NSRect?,
        visible: NSRect,
        size: CGSize,
        side: PaletteAnchorPlacement.Side,
        gap: CGFloat,
        shadowMargin: CGFloat
    ) -> NSRect {
        let cardWidth = size.width - 2 * shadowMargin
        var cardLeft = control.minX
        if let pane, pane.width >= cardWidth {
            cardLeft = min(max(cardLeft, pane.minX), pane.maxX - cardWidth)
        }
        var origin = NSPoint(
            x: cardLeft - shadowMargin,
            y: side == .above
                ? control.maxY + gap - shadowMargin
                : control.minY - gap - size.height + shadowMargin
        )
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        return NSRect(origin: origin, size: size)
    }

    /// The anchor view's frame on screen while it is shown in `parent`, else nil.
    private func anchorRect(in parent: NSWindow?) -> NSRect? {
        guard let view = anchorView, let window = view.window, window === parent, !view.isHiddenOrHasHiddenAncestor,
              view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    /// Converts a control rect inside `anchorView` to screen coordinates while `anchorView` is shown in `parent`.
    private func controlRect(_ rectInView: CGRect, in parent: NSWindow?) -> NSRect? {
        guard let view = anchorView, let window = view.window, window === parent, !view.isHiddenOrHasHiddenAncestor,
              view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        return window.convertToScreen(view.convert(rectInView, to: nil))
    }
}
