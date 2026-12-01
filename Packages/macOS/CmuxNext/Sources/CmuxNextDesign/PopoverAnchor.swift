public import AppKit

/// Shared local-coordinate anchoring for transient menus and popovers.
///
/// AppKit's menu and popover presenters do their own screen-edge flipping. The
/// important part we control is the source rect and point: derive it from the
/// trigger's bounds, in that trigger's coordinate space, so titlebar/content
/// scale and flipped views cannot introduce an offset.
public struct CmuxPopoverAnchor {
    public init() {}
    public static let defaultGap: CGFloat = 6

    /// The point at the trigger's leading edge for an `NSMenu.popUp` call.
    /// AppKit flips the menu when the preferred side has no room.
    public static func menuPoint(in view: NSView, gap: CGFloat = defaultGap,
                                 edge: NSRectEdge = .maxY) -> NSPoint {
        point(MenuPointRequest(bounds: WireRect(view.bounds), flipped: view.isFlipped, gap: gap, edge: edge.wire))
    }

    /// The point for `menu` opened from `view`: under it, or above it when `view` sits in an
    /// omnibar row at the bottom of its pane (`NSView.toolbarOpensUpward`), so the menu opens
    /// toward the page instead of past the window's bottom edge.
    public static func menuPoint(for menu: NSMenu, in view: NSView, gap: CGFloat = defaultGap) -> NSPoint {
        guard view.toolbarOpensUpward else { return menuPoint(in: view, gap: gap) }
        return point(MenuPointRequest(bounds: WireRect(view.bounds), flipped: view.isFlipped, gap: gap,
                                      opensUpward: true, menuHeight: menu.size.height))
    }

    /// cmux-design-core's `popup.popoverMenuPoint`.
    private static func point(_ request: MenuPointRequest) -> NSPoint {
        DesignCore.value("popup.popoverMenuPoint", request, as: WirePoint.self,
                         else: WirePoint(request.bounds.rect.origin)).point
    }

    /// The same point converted into the coordinate space used by the menu
    /// presenter when the trigger is a descendant of that view.
    public static func menuPoint(for trigger: NSView, in presenter: NSView,
                                 gap: CGFloat = defaultGap, edge: NSRectEdge = .maxY) -> NSPoint {
        let local = menuPoint(in: trigger, gap: gap, edge: edge)
        return presenter.convert(local, from: trigger)
    }

    /// The complete trigger rect for `NSPopover.show(relativeTo:of:)`.
    public static func rect(in view: NSView) -> NSRect { view.bounds }
}

private nonisolated struct MenuPointRequest: Encodable {
    let bounds: WireRect
    let flipped: Bool
    let gap: CGFloat
    var edge = "maxY"
    var opensUpward = false
    var menuHeight: CGFloat = 0
}

private extension NSRectEdge {
    /// The edge as `popup.popoverMenuPoint` spells it.
    var wire: String {
        switch self {
        case .minX: "minX"
        case .minY: "minY"
        case .maxX: "maxX"
        default: "maxY"
        }
    }
}
