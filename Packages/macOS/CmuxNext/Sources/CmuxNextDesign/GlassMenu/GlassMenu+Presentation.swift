public import AppKit

/// Unified ``GlassMenu`` entry points for context menus, anchored control menus, and pointer menus
/// across the app, replacing raw `NSMenu.popUp` and `NSMenu.popUpContextMenu` calls.
extension GlassMenu {
    struct ContextEventKey: Equatable {
        let windowNumber: Int
        let eventNumber: Int
        let timestamp: TimeInterval

        init(_ event: NSEvent) {
            windowNumber = event.windowNumber
            eventNumber = event.eventNumber
            timestamp = event.timestamp
        }
    }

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

    private static func findMenu(in view: NSView?) -> GlassMenu? {
        guard let view else { return nil }
        if let list = view as? GlassMenuListView { return list.owner }
        for subview in view.subviews {
            if let found = findMenu(in: subview) { return found }
        }
        return nil
    }

    /// Opens `menu` as a ``GlassMenu`` at `event`'s pointer in `view`'s visible window and returns `nil`
    /// so `NSView.menu(for:)` suppresses AppKit's native menu. When `view` has no visible window (for
    /// example headless unit tests inspecting `view.menu(for:)`), returns `menu.withoutSystemItems()`.
    @discardableResult
    public static func popUpContextMenu(_ menu: NSMenu?, for event: NSEvent, in view: NSView,
                                        onClose: (() -> Void)? = nil) -> NSMenu? {
        let key = ContextEventKey(event)
        if let window = view.window, activeRoot(in: window)?.triggerEventKey == key { return nil }
        guard let menu = NSMenu.withoutSystemItems(menu) else { return nil }
        guard let window = view.window, window.isVisible else { return menu }
        let screenPoint = window.convertPoint(toScreen: event.locationInWindow)
        let glass = GlassMenu(menu: menu)
        glass.triggerEventKey = key
        glass.onClose = onClose
        if !glass.show(at: CGRect(origin: screenPoint, size: .zero), in: window, preferred: .below,
                       scope: view.themeScope.fullStrength) {
            onClose?()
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
    /// Pass `toggleAnchor` so clicking the same control toggles the open menu closed.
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
        return glass.show(at: screenRect, in: window, preferred: preferred, trailing: trailing,
                          scope: view.themeScope.fullStrength)
    }

    /// Opens `menu` as a ``GlassMenu`` at a view-local `point` (pointer / page context menus).
    /// `onFinished` runs after any chosen row's action has fired (or with `nil` when dismissed).
    /// Returns `false` without invoking `onFinished` when `view` has no visible window or the menu cannot show.
    @discardableResult
    public static func popUpAtPointer(_ menu: NSMenu, at point: CGPoint, in view: NSView,
                                      onFinished: ((NSMenuItem?) -> Void)? = nil) -> Bool {
        menu.withoutSystemItems()
        guard let window = view.window, window.isVisible else { return false }
        let screenPoint = window.convertPoint(toScreen: view.convert(point, to: nil))
        let glass = GlassMenu(menu: menu)
        glass.onFinished = onFinished
        return glass.show(at: CGRect(origin: screenPoint, size: .zero), in: window, preferred: .below,
                          scope: view.themeScope.fullStrength)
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
                                       onClose: (() -> Void)? = nil, fallback: () -> Void) {
        if popUp(menu, at: rect, in: view, preferred: preferred, trailing: trailing, onClose: onClose) { return }
        fallback()
        onClose?()
    }

    /// Opens `menu` as a ``GlassMenu`` at `event` when visible; otherwise falls back to `NSMenu.popUpContextMenu`.
    public static func presentContextMenu(_ menu: NSMenu, for event: NSEvent, in view: NSView) {
        if popUpContextMenu(menu, for: event, in: view) != nil {
            NSMenu.popUpContextMenu(menu.withoutSystemItems(), with: event, for: view)
        }
    }

    // MARK: Press tracking

    /// Follows the press that opened the menu, as an `NSMenu` tracks the press on its pop-up button
    /// (Lawrence, 2026-11-17: "now mousedown drag mouseup doesnt work like it does natively"). The
    /// control that took the press keeps the mouse, so its drags and its release reach the control,
    /// never the menu's panels: the control hands each one here.
    ///
    /// - Parameter event: a `leftMouseDragged` or `leftMouseUp` of the press, in the control's window.
    public func trackPress(_ event: NSEvent) {
        let root = root
        guard !root.closed, root.isShown, let window = event.window else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        let hit = root.hit(at: point)
        switch event.type {
        case .leftMouseDragged:
            guard let (menu, index) = hit else {
                root.deepest.list.highlight(nil)
                return
            }
            if let index, let item = menu.list.row(at: index)?.item, item.isEnabled {
                menu.hovered(index)
            } else if menu.child == nil {
                menu.list.highlight(nil)
            }
        case .leftMouseUp:
            if let (menu, index) = hit {
                guard let index, let item = menu.list.row(at: index)?.item, item.view == nil, item.isEnabled, item.submenu == nil,
                      !(item is GlassMenuStepperItem) else { return }
                root.finish(runs: item)
                return
            }
            if root.isOnAnchor(screenPoint: point) { return }
            root.finish(runs: nil)
        default:
            return
        }
    }

    /// The last open menu of the chain (the root without a submenu open).
    private var deepest: GlassMenu { child?.deepest ?? self }

    /// The menu of the chain under `point` (screen), innermost first, with the row under it (nil on
    /// the inset or a gap).
    private func hit(at point: CGPoint) -> (GlassMenu, Int?)? {
        var chain: [GlassMenu] = []
        var menu: GlassMenu? = self
        while let current = menu {
            chain.append(current)
            menu = current.child
        }
        for current in chain.reversed() where current.isShown && current.panel.popupCardFrame.contains(point) {
            let local = current.list.convert(current.panel.convertPoint(fromScreen: point), from: nil)
            return (current, current.list.index(at: local))
        }
        return nil
    }

    private func isOnAnchor(screenPoint point: CGPoint) -> Bool {
        guard let anchor = anchorView, let window = anchor.window else { return false }
        return anchor.bounds.contains(anchor.convert(window.convertPoint(fromScreen: point), from: nil))
    }
}
