public import AppKit

/// Coordinate-safe anchoring for `NSSharingServicePicker.show(relativeTo:of:preferredEdge:)`
/// across split panes, flipped and unflipped views, and top or bottom toolbars.
///
/// AppKit converts `rect` from `view`'s local coordinate space into window and screen space
/// and interprets `preferredEdge` in `view`'s coordinate orientation. Using
/// `NSSharingServicePicker.standardShareMenuItem` inside a popped-up `NSMenu` bypasses view
/// anchoring (AppKit falls back to the key window's top-left corner, outside split panes).
/// Computing the anchor here guarantees a live, attached view, a non-zero rect clamped inside
/// the pane's bounds, and the right vertical edge for `view.isFlipped` and `toolbarOpensUpward`.
public struct SharingPickerAnchor: Equatable {
    /// Default inset from a pane's trailing top/bottom corner when no toolbar control is visible.
    public nonisolated static let defaultPaneInset: CGFloat = 16

    public let view: NSView
    public let rect: NSRect
    public let preferredEdge: NSRectEdge

    public init(view: NSView, rect: NSRect, preferredEdge: NSRectEdge) {
        self.view = view
        self.rect = rect
        self.preferredEdge = preferredEdge
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.view === rhs.view && lhs.rect == rhs.rect && lhs.preferredEdge == rhs.preferredEdge
    }

    // MARK: Pure geometry

    /// Preferred vertical edge in `view`'s coordinate space: opens below the anchor unless
    /// `opensUpward` is true (e.g. a bottom-docked browser toolbar).
    public nonisolated static func verticalEdge(isFlipped: Bool, opensUpward: Bool = false) -> NSRectEdge {
        if opensUpward {
            return isFlipped ? .minY : .maxY
        }
        return isFlipped ? .maxY : .minY
    }

    /// Converts a top-left viewport point (such as Chromium's context-menu coordinates) into
    /// a view's local coordinate space.
    public nonisolated static func localPoint(fromTopLeft point: CGPoint, in bounds: CGRect, isFlipped: Bool) -> CGPoint {
        let x = bounds.minX + point.x
        let y = isFlipped ? (bounds.minY + point.y) : (bounds.maxY - point.y)
        return CGPoint(x: x, y: y)
    }

    /// Non-zero 1×1 rect (shrunk only if `bounds` is smaller than 1 pt) clamped inside `bounds`.
    /// Returns nil when `bounds` is empty or non-finite.
    public nonisolated static func pointRect(at point: CGPoint, in bounds: CGRect) -> NSRect? {
        guard isValidNonEmpty(bounds) else { return nil }
        let width = min(1, bounds.width)
        let height = min(1, bounds.height)
        let targetX = point.x.isFinite ? point.x : bounds.midX
        let targetY = point.y.isFinite ? point.y : bounds.midY
        let x = min(max(targetX, bounds.minX), bounds.maxX - width)
        let y = min(max(targetY, bounds.minY), bounds.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// Clamps `rect` inside `bounds` and guarantees a non-empty result. If `rect` does not
    /// intersect `bounds` (e.g. a zero rect or scrolled-off element), clamps its center point.
    public nonisolated static func clampedRect(_ rect: NSRect, in bounds: CGRect) -> NSRect? {
        guard isValidNonEmpty(bounds) else { return nil }
        if isFinite(rect) {
            let visible = rect.intersection(bounds)
            if !visible.isNull, visible.width > 0, visible.height > 0 {
                return visible
            }
            return pointRect(at: CGPoint(x: rect.midX, y: rect.midY), in: bounds)
        }
        return pointRect(at: CGPoint(x: bounds.midX, y: bounds.midY), in: bounds)
    }

    /// Inset anchor rect inside a pane when a toolbar button is hidden or collapsed (for example,
    /// a keyboard shortcut or palette trigger with the browser toolbar hidden).
    public nonisolated static func paneFallbackRect(in bounds: CGRect, isFlipped: Bool, opensUpward: Bool = false,
                                                    isRightToLeft: Bool = false,
                                                    inset: CGFloat = defaultPaneInset) -> NSRect? {
        guard isValidNonEmpty(bounds) else { return nil }
        let safeInset = inset.isFinite ? max(0, inset) : defaultPaneInset
        let dx = min(safeInset, bounds.width / 2)
        let dy = min(safeInset, bounds.height / 2)
        let x = isRightToLeft ? (bounds.minX + dx) : (bounds.maxX - dx)
        let y: CGFloat
        if opensUpward {
            y = isFlipped ? (bounds.maxY - dy) : (bounds.minY + dy)
        } else {
            y = isFlipped ? (bounds.minY + dy) : (bounds.maxY - dy)
        }
        return pointRect(at: CGPoint(x: x, y: y), in: bounds)
    }

    private nonisolated static func isFinite(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite
    }

    private nonisolated static func isValidNonEmpty(_ rect: CGRect) -> Bool {
        isFinite(rect) && rect.width > 0 && rect.height > 0
    }

    // MARK: AppKit view anchoring

    /// True when `view` is attached to a window, visible, and has non-empty bounds.
    public static func isEligibleAnchor(_ view: NSView) -> Bool {
        view.window != nil && !view.isHiddenOrHasHiddenAncestor && isValidNonEmpty(view.bounds)
    }

    /// Anchor for a right-click context menu whose click `location` is in top-left viewport
    /// coordinates of `view` (such as Chromium's `BrowserContextMenuRequest.location`).
    /// Falls back to `fallbackControls` or `fallbackPane` if `view` is detached or empty.
    public static func forContextMenuClick(atTopLeft location: CGPoint, in view: NSView,
                                           fallbackControls: [NSView?] = [],
                                           fallbackPane: NSView? = nil) -> SharingPickerAnchor? {
        if isEligibleAnchor(view) {
            let local = localPoint(fromTopLeft: location, in: view.bounds, isFlipped: view.isFlipped)
            if let rect = pointRect(at: local, in: view.bounds) {
                return SharingPickerAnchor(view: view, rect: rect,
                                           preferredEdge: verticalEdge(isFlipped: view.isFlipped))
            }
        }
        return forControl(nil, fallbackViews: fallbackControls, fallbackPane: fallbackPane ?? view)
    }

    /// Anchor for a toolbar button or shortcut trigger. Prefers `control`, then the first visible
    /// view in `fallbackViews`, and finally a trailing inset rect inside `fallbackPane`.
    public static func forControl(_ control: NSView?, fallbackViews: [NSView?] = [],
                                  fallbackPane: NSView? = nil,
                                  paneInset: CGFloat = defaultPaneInset) -> SharingPickerAnchor? {
        let candidates = ([control] + fallbackViews).compactMap { $0 }
        if let target = candidates.first(where: isEligibleAnchor) {
            let opensUpward = target.toolbarOpensUpward
            return SharingPickerAnchor(view: target, rect: target.bounds,
                                       preferredEdge: verticalEdge(isFlipped: target.isFlipped, opensUpward: opensUpward))
        }
        if let pane = fallbackPane, isEligibleAnchor(pane) {
            let opensUpward = pane.toolbarOpensUpward
            let rtl = pane.userInterfaceLayoutDirection == .rightToLeft
            if let rect = paneFallbackRect(in: pane.bounds, isFlipped: pane.isFlipped,
                                           opensUpward: opensUpward, isRightToLeft: rtl, inset: paneInset) {
                return SharingPickerAnchor(view: pane, rect: rect,
                                           preferredEdge: verticalEdge(isFlipped: pane.isFlipped, opensUpward: opensUpward))
            }
        }
        return nil
    }

    /// Anchor for a point in screen coordinates (e.g. `NSEvent.mouseLocation` captured when a
    /// menu item fired), converted into `view`'s coordinate space and clamped inside `view.bounds`.
    public static func forScreenPoint(_ screenPoint: NSPoint, in view: NSView) -> SharingPickerAnchor? {
        guard isEligibleAnchor(view), let window = view.window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        return forWindowPoint(windowPoint, in: view)
    }

    /// Anchor for a point in `view.window`'s base coordinate space, converted into `view` and
    /// clamped inside `view.bounds`.
    public static func forWindowPoint(_ windowPoint: NSPoint, in view: NSView) -> SharingPickerAnchor? {
        guard isEligibleAnchor(view) else { return nil }
        let local = view.convert(windowPoint, from: nil)
        guard let rect = pointRect(at: local, in: view.bounds) else { return nil }
        return SharingPickerAnchor(view: view, rect: rect,
                                   preferredEdge: verticalEdge(isFlipped: view.isFlipped))
    }

    /// Anchor for an element rect already in `view`'s local coordinate space, clamped inside
    /// `view.bounds`.
    public static func forRect(_ rect: NSRect, in view: NSView, opensUpward: Bool = false) -> SharingPickerAnchor? {
        guard isEligibleAnchor(view), let clamped = clampedRect(rect, in: view.bounds) else { return nil }
        return SharingPickerAnchor(view: view, rect: clamped,
                                   preferredEdge: verticalEdge(isFlipped: view.isFlipped, opensUpward: opensUpward))
    }

    /// Shows `picker` relative to this anchor if `view` is still attached and visible.
    public func show(picker: NSSharingServicePicker) {
        guard Self.isEligibleAnchor(view) else { return }
        picker.show(relativeTo: rect, of: view, preferredEdge: preferredEdge)
    }
}
