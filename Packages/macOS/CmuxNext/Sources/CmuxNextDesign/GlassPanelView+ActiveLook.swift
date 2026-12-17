public import AppKit

@available(macOS 26.0, *)
extension ActiveLookGlassEffectView {
    /// Runs a glass update inside this view's ``ActiveLookScope``, re-evaluating key state once if
    /// calibration just completed on a non-key window.
    func during(_ body: () -> Void) {
        guard let scope else { return body() }
        let uncalibrated = scope.materialSite == nil
        scope.during(window, body)
        if uncalibrated, scope.materialSite != nil, let window, !window.isKeyWindow { windowChangedKeyState() }
    }

    /// Attaches this view's window to `scope` before `addChildWindow` and initial layout run, so a
    /// non-key popup panel (e.g. a hover-opened submenu) builds its Liquid Glass graph in the active
    /// look on frame 1 instead of drawing inactive frost until it becomes key. Returns whether the
    /// tracked window or scope changed.
    @discardableResult
    func attachInheritedScope(_ scope: ActiveLookScope, in targetWindow: NSWindow) -> Bool {
        guard pinnedScope == nil, window === targetWindow else { return false }
        let changed = countedWindow !== targetWindow || countedScope !== scope
        if changed {
            if let countedWindow { countedScope?.detach(from: countedWindow) }
            scope.install()
            scope.attach(to: targetWindow)
            (countedWindow, countedScope) = (targetWindow, scope)
            needsLayout = true
            needsDisplay = true
        }
        return changed
    }

    /// Detaches any inherited scope when a reused panel moves under a window with no app active-look scope.
    /// Returns whether an attachment was cleared.
    @discardableResult
    func detachInheritedScopeIfNeeded() -> Bool {
        guard pinnedScope == nil, let countedWindow else { return false }
        countedScope?.detach(from: countedWindow)
        self.countedWindow = nil
        countedScope = nil
        needsLayout = true
        needsDisplay = true
        return true
    }

    /// Flushes AppKit's cached key-state glass environment under `scope` so an `NSGlassEffectView`
    /// initialized before `attachInheritedScope` immediately renders in the active look.
    func refreshInheritedActiveLook() {
        guard window != nil else { return }
        windowChangedKeyState()
    }
}

extension NSWindow {
    /// Attaches every ``ActiveLookGlassEffectView`` in this window's content tree to its own or
    /// `parent`'s inherited ``ActiveLookScope`` before layout or display runs. Returns whether any
    /// glass view's tracked window or scope changed.
    @discardableResult
    @MainActor
    public func prepareInheritedActiveLook(for parent: NSWindow) -> Bool {
        guard #available(macOS 26.0, *), let root = contentView else { return false }
        var changed = false
        if let scope = backdropActiveLook ?? parent.inheritedActiveLook {
            Self.visitActiveLookGlass(in: root) {
                if $0.attachInheritedScope(scope, in: self) { changed = true }
            }
        } else {
            Self.visitActiveLookGlass(in: root) {
                if $0.detachInheritedScopeIfNeeded() { changed = true }
            }
        }
        return changed
    }

    /// Re-evaluates AppKit's key-state glass environment in this window when it orders in without
    /// taking key (`makeKey == false` or `!canBecomeKey`), so Liquid Glass draws active on frame 1.
    @MainActor
    public func refreshInheritedActiveLook() {
        guard #available(macOS 26.0, *), let root = contentView else { return }
        if !sendForcedWindowChangedKeyState() {
            Self.visitActiveLookGlass(in: root) { $0.refreshInheritedActiveLook() }
        }
    }

    @available(macOS 26.0, *)
    @MainActor
    private static func visitActiveLookGlass(in view: NSView, _ body: (ActiveLookGlassEffectView) -> Void) {
        if let glass = view as? ActiveLookGlassEffectView { body(glass) }
        for subview in view.subviews { visitActiveLookGlass(in: subview, body) }
    }
}
