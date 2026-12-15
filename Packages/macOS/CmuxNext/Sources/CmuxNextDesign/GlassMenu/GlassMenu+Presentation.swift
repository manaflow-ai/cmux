public import AppKit

/// Unified ``GlassMenu`` entry points for left-click anchored control menus across the app.
/// Standard right-click context menus stay native AppKit `NSMenu`.
extension GlassMenu {
    /// Finds any open root ``GlassMenu`` hosted in `window`'s child windows (or across `NSApp.windows`
    /// when `window` is nil), avoiding any global singleton or mutable static state.
    static func activeRoot(in window: NSWindow? = nil) -> GlassMenu? {
        let candidates: [NSWindow] = if let window {
            window.childWindows ?? []
        } else {
            NSApp?.windows ?? []
        }
        for candidate in candidates where candidate is NativePopupPanel {
            guard let menu = findMenu(in: candidate.contentView), menu.parentMenu == nil, menu.isShown else { continue }
            return menu
        }
        return nil
    }

    /// Whether `menu` (or a submenu already filled) has a visible item with a view of its own other than
    /// the identity header: a ``GlassMenu`` skips such rows, so a menu that needs them stays native.
    public static func hasForeignViews(_ menu: NSMenu) -> Bool {
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu.items.contains { item in
            guard !item.isHidden else { return false }
            if let view = item.view, !(view is MenuIdentityHeaderView) { return true }
            return item.submenu.map(hasForeignViews) ?? false
        }
    }

    /// Ends `menu`'s tracking as `NSMenu.cancelTracking()` does, also while it shows as a
    /// ``GlassMenu`` (CLI and automation choose and dismiss).
    public static func cancelTracking(_ menu: NSMenu) {
        if let glass = activeRoot(), glass.menu === menu { glass.close() } else { menu.cancelTracking() }
    }

    /// Hands a held press's `leftMouseDragged` or `leftMouseUp` to the menu open from `anchor`
    /// (``trackPress(_:)``), for a view that opens its menu on mouse-down without being a
    /// ``GlassMenuAnchorControl``. False when no menu shows from `anchor`.
    @discardableResult
    public static func trackPress(_ event: NSEvent, anchoredTo anchor: NSView) -> Bool {
        guard let active = activeRoot(in: anchor.window), active.anchorView === anchor else { return false }
        active.trackPress(event)
        return true
    }

    private static func findMenu(in view: NSView?) -> GlassMenu? {
        guard let view else { return nil }
        if let list = view as? GlassMenuListView { return list.owner }
        for subview in view.subviews {
            if let found = findMenu(in: subview) { return found }
        }
        return nil
    }

    /// Opens `menu` as a ``GlassMenu`` anchored to `control` (with `preferred` side and `trailing`
    /// edge alignment). Clicking the same `control` while its menu is open toggles it closed.
    /// Returns `true` when shown or toggled closed; returns `false` without invoking `onClose` when
    /// `control` has no visible window or the menu has no visible rows.
    @discardableResult
    public static func popUp(_ menu: NSMenu, from control: NSView, preferred: PopupPlacement.Side = .below,
                             trailing: Bool = false, onClose: (() -> Void)? = nil) -> Bool {
        if let active = activeRoot(in: control.window), active.anchorView === control {
            active.close()
            onClose?()
            return true
        }
        menu.withoutSystemItems()
        guard let window = control.window, window.isVisible else { return false }
        let glass = GlassMenu(menu: menu)
        glass.onClose = onClose
        return glass.show(from: control, preferred: preferred, trailing: trailing)
    }

    /// Opens `menu` as a ``GlassMenu`` anchored to `rect` in `view`'s coordinates.
    /// Pass `toggleAnchor` so clicking the same control toggles the open menu closed and forwards
    /// held-press drag/release events when `toggleAnchor` conforms to ``GlassMenuAnchorControl``.
    /// Returns `false` without invoking `onClose` when `view` has no visible window or the menu cannot show.
    @discardableResult
    public static func popUp(_ menu: NSMenu, at rect: CGRect, in view: NSView,
                             preferred: PopupPlacement.Side = .below, trailing: Bool = false,
                             toggleAnchor: NSView? = nil, onClose: (() -> Void)? = nil) -> Bool {
        if let toggleAnchor, let active = activeRoot(in: view.window), active.anchorView === toggleAnchor {
            active.close()
            onClose?()
            return true
        }
        menu.withoutSystemItems()
        guard let window = view.window, window.isVisible else { return false }
        let screenRect = window.convertToScreen(view.convert(rect, to: nil))
        let glass = GlassMenu(menu: menu)
        glass.anchorView = toggleAnchor
        glass.onClose = onClose
        guard glass.show(at: screenRect, in: window, preferred: preferred, trailing: trailing,
                         scope: view.themeScope.fullStrength) else { return false }
        glass.attachAnchorControl(toggleAnchor as? any GlassMenuAnchorControl)
        return true
    }

    /// Opens `menu` as a ``GlassMenu`` from `control` when visible; otherwise runs `fallback` then `onClose`.
    public static func popUpOrFallback(_ menu: NSMenu, from control: NSView, preferred: PopupPlacement.Side = .below,
                                       trailing: Bool = false, onClose: (() -> Void)? = nil, fallback: () -> Void) {
        if popUp(menu, from: control, preferred: preferred, trailing: trailing, onClose: onClose) { return }
        fallback()
        onClose?()
    }

    /// Opens `menu` as a ``GlassMenu`` at `rect` in `view` when visible; otherwise runs `fallback` then `onClose`.
    public static func popUpOrFallback(_ menu: NSMenu, at rect: CGRect, in view: NSView,
                                       preferred: PopupPlacement.Side = .below, trailing: Bool = false,
                                       toggleAnchor: NSView? = nil, onClose: (() -> Void)? = nil, fallback: () -> Void) {
        if popUp(menu, at: rect, in: view, preferred: preferred, trailing: trailing,
                 toggleAnchor: toggleAnchor, onClose: onClose) { return }
        fallback()
        onClose?()
    }
}
