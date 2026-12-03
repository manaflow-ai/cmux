public import AppKit

/// Where a popover or menu opened from a control goes: just under the control, lined up with
/// one of its edges.
///
/// A popup opened from a button opens at that button, never at the edge of the row or panel
/// the button sits in (Lawrence 2026-10-19: the group header's more button opened its editor
/// at the sidebar's leading edge, far from the button in a wide sidebar). A trailing control
/// (a more button at the end of a row) takes ``Edge/trailing``; a name or a pointer takes
/// ``Edge/leading``. A popup with no room below opens above the control, and one that would
/// leave the screen slides back onto it.
///
/// ```swift
/// let anchor = PopupAnchor(rect: buttonOnScreen, edge: .trailing)
/// let card = anchor.cardFrame(size: size, visible: screen.visibleFrame)
/// ```
public nonisolated struct PopupAnchor: Sendable, Equatable {
    /// The control edge the popup lines up with.
    public enum Edge: String, Sendable, Equatable, Encodable {
        /// The popup's leading edge on the control's leading edge (it extends toward the trailing side).
        case leading
        /// The popup's trailing edge on the control's trailing edge (it extends toward the leading side).
        case trailing
    }

    /// The control's rect, in the coordinates the caller places the popup in.
    public let rect: CGRect
    /// The control edge the popup lines up with.
    public let edge: Edge
    /// The space between the control and the popup.
    public let gap: CGFloat
    /// The least space a card keeps from the visible frame's edges.
    public let margin: CGFloat

    /// An anchor at `rect`.
    /// - Parameters:
    ///   - rect: The control's rect.
    ///   - edge: The control edge the popup lines up with.
    ///   - gap: The space between the control and the popup; `Metrics.space1` by default, the
    ///     gap every sidebar popup kept.
    ///   - margin: The least space a card keeps from the screen's edges; `Metrics.space2` by default.
    @MainActor
    public init(rect: CGRect, edge: Edge, gap: CGFloat = Metrics.space1, margin: CGFloat = Metrics.space2) {
        self.rect = rect
        self.edge = edge
        self.gap = gap
        self.margin = margin
    }

    /// An anchor at a point (a right-click): the popup opens with its leading edge there.
    /// - Parameter point: The point, in the coordinates the caller places the popup in.
    @MainActor
    public init(point: CGPoint) {
        self.init(rect: CGRect(origin: point, size: .zero), edge: .leading, gap: 0)
    }

    /// The frame of a card of `size` under the control, in screen coordinates (y up).
    ///
    /// The card lines up with ``edge``; with no room under the control it opens above it. When
    /// the card's side leaves no room, it lines up with the control's other edge, and it slides
    /// sideways, then up or down, to stay inside the area it keeps to: the window on each axis
    /// the card fits in (sidebar sweep 2026-10-21: an editor wider than the sidebar hung past
    /// the window's edge), else the screen.
    /// - Parameters:
    ///   - size: The card's size.
    ///   - visible: The screen's visible frame; nil (no screen, as on a machine with no display)
    ///     keeps the card to `window` alone, and with no window either places it without clamping.
    ///   - window: The frame of the window the card opens over, in the same coordinates.
    /// - Returns: The card's frame.
    public func cardFrame(size: CGSize, visible: CGRect?, window: CGRect? = nil) -> CGRect {
        let request = PopupGeometry(anchor: self, size: WireSize(size), visible: visible.map(WireRect.init),
                                    window: window.map(WireRect.init))
        let fallback = CGRect(x: edge == .leading ? rect.minX : rect.maxX - size.width, y: rect.minY - gap - size.height,
                              width: size.width, height: size.height)
        return DesignCore.value("popup.anchorCard", request, as: WireRect.self, else: WireRect(fallback)).rect
    }

    /// The point `NSMenu.popUp(positioning:at:in:)` takes to open a menu of `size` under the
    /// control, lined up with ``edge``, in the coordinates of the view the menu opens in.
    ///
    /// The menu itself moves back onto the screen and opens above at the screen's bottom.
    /// - Parameters:
    ///   - size: The menu's size (`NSMenu.size`).
    ///   - flipped: Whether the view's y axis points down (`NSView.isFlipped`).
    /// - Returns: The menu's top-leading corner.
    public func menuOrigin(size: CGSize, flipped: Bool) -> NSPoint {
        let request = PopupGeometry(anchor: self, size: WireSize(size), flipped: flipped)
        let fallback = WirePoint(CGPoint(x: rect.minX, y: flipped ? rect.maxY + gap : rect.minY - gap))
        return DesignCore.value("popup.anchorMenuOrigin", request, as: WirePoint.self, else: fallback).point
    }
}

/// cmux-design-core's `overlay::popup_model::anchor::PopupAnchor` (`rect`, `edge`, `gap`, `margin`).
nonisolated extension PopupAnchor: Encodable {
    private enum Keys: String, CodingKey { case rect, edge, gap, margin }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(WireRect(rect), forKey: .rect)
        try container.encode(edge, forKey: .edge)
        try container.encode(gap, forKey: .gap)
        try container.encode(margin, forKey: .margin)
    }
}
