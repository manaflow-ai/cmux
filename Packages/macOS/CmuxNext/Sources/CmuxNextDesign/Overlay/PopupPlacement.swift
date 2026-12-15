public import AppKit

/// Where a page's menu goes once it has no room in its web view (cx-6k6cg): like a Mac menu, on
/// the screen past the window's edge. Below the anchor when it fits on the screen, else above,
/// else on the side with more room, slid inside the available frame. Screen coordinates (y up).
public nonisolated struct PopupPlacement {
    public nonisolated init() {}
    public enum Side: String, Sendable { case below, above }

    /// The horizontal side used by a submenu that opens beside its parent row.
    public enum HorizontalSide: String, Sendable { case right, left }

    /// The vertical gap between a control anchor and the popup opened below or above it.
    public static let defaultGap: CGFloat = 1

    /// The popup's frame on `screen` (its visible frame) for content of `size` at `anchor`.
    /// `preferred` is the side the page asked for; `trailing` aligns the popup's trailing edge
    /// with the anchor's instead of its leading edge, and `centered` (over `trailing`) centers
    /// it on the anchor, as an `NSPopover` sits under the control it opens from.
    public static func frame(anchor: CGRect, size: CGSize, preferred: Side, trailing: Bool = false, centered: Bool = false,
                             screen: CGRect, gap: CGFloat = defaultGap, margin: CGFloat = 6) -> (frame: CGRect, side: Side) {
        let request = PopupGeometry(anchor: WireRect(anchor), size: WireSize(size), screen: WireRect(screen),
                                    preferred: preferred.rawValue, trailing: trailing, centered: centered, gap: gap, margin: margin)
        let placed = DesignCore.value("popup.placement", request, as: Placed.self,
                                      else: Placed(frame: WireRect(CGRect(origin: anchor.origin, size: size)), side: preferred.rawValue))
        return (placed.frame.rect, Side(rawValue: placed.side) ?? preferred)
    }

    /// The gap between a submenu and the row it opens beside (``sideBySideFrame(anchor:size:screen:gap:margin:)``).
    public static let sideGap: CGFloat = 4

    /// The frame for a submenu opened beside its parent row. It prefers the right side and
    /// flips to the left when the card would not fit; its vertical position follows the row and
    /// is clamped to the visible screen. The returned side is useful for diagnostics and tests.
    public static func sideBySideFrame(anchor: CGRect, size: CGSize, screen: CGRect, gap: CGFloat = sideGap,
                                       margin: CGFloat = 6) -> (frame: CGRect, side: HorizontalSide) {
        let request = PopupGeometry(anchor: WireRect(anchor), size: WireSize(size), screen: WireRect(screen), gap: gap, margin: margin)
        let placed = DesignCore.value("popup.sideBySide", request, as: Placed.self,
                                      else: Placed(frame: WireRect(CGRect(origin: anchor.origin, size: size)), side: "right"))
        return (placed.frame.rect, HorizontalSide(rawValue: placed.side) ?? .right)
    }

    /// A point anchor is the pointer: keep a corner at the click, inside the window on its display.
    /// Control-anchored host panels can extend past the window as before.
    @MainActor
    static func frame(anchor: CGRect, size: CGSize, preferred: Side, trailing: Bool, centered: Bool = false,
                      in window: NSWindow, screen: CGRect) -> (frame: CGRect, side: Side) {
        guard anchor.size == .zero else {
            return frame(anchor: anchor, size: size, preferred: preferred, trailing: trailing, centered: centered, screen: screen)
        }
        return frame(anchor: anchor, size: size, preferred: .below, trailing: trailing,
                     screen: pointerViewport(in: window, screen: screen), gap: 0, margin: 0)
    }

    @MainActor
    static func pointerViewport(in window: NSWindow, screen: CGRect) -> CGRect {
        let content = screen.intersection(window.convertToScreen(window.contentLayoutRect))
        return content.isEmpty ? screen : content
    }

    /// The space AppKit may track a pointer menu in, including menus WebKit presents itself.
    static func pointerConfinement(at point: CGPoint, size: CGSize, viewport: CGRect) -> CGRect {
        let request = PopupGeometry<WireRect>(point: WirePoint(point), size: WireSize(size), viewport: WireRect(viewport))
        return DesignCore.value("popup.pointerConfinement", request, as: WireRect.self, else: WireRect(viewport)).rect
    }

    /// The screen a popup at `anchor` belongs on: the one holding the anchor's center, else
    /// `fallback`'s, else the main screen.
    @MainActor
    public static func screen(for anchor: CGRect, fallback: NSWindow?) -> NSScreen? {
        let center = CGPoint(x: anchor.midX, y: anchor.midY)
        return NSScreen.screens.first { $0.frame.contains(center) } ?? fallback?.screen ?? NSScreen.main
    }
}

/// A frame and the side it went on, as cmux-design-core's `popup.placement` and `popup.sideBySide` answer.
private nonisolated struct Placed: Decodable {
    let frame: WireRect
    let side: String
}

/// The geometry `popup.*` placement and anchor ops read (cmux-design-core
/// `overlay::popup_model`); each op reads its own fields and an absent one takes the op's default.
nonisolated struct PopupGeometry<Anchor: Encodable>: Encodable {
    var anchor: Anchor?
    var point: WirePoint?
    var size: WireSize
    var screen: WireRect?
    var viewport: WireRect?
    var visible: WireRect?
    var window: WireRect?
    var preferred: String?
    var trailing: Bool?
    var centered: Bool?
    var flipped: Bool?
    var gap: CGFloat?
    var margin: CGFloat?
}
