import AppKit
import ObjectiveC

/// An embedded page window is on screen exactly when its parent window is
/// (https://github.com/manaflow-ai/cmux/issues/45785).
///
/// A hosted page (``CEFLayerHosting``) draws in the cmux window's own layers.
/// Its `CefNSWindow` is only the page's input window, a child of the cmux
/// window that draws nothing. Chromium still reads that window's own
/// `-isOnActiveSpace` and `-occlusionState` on each of its occlusion flips
/// (`NativeWidgetNSWindowBridge::OnSpaceActivationMayHaveChanged`). A
/// hidden answer there sets the page's compositor invisible: it stops drawing,
/// Viz releases its backbuffers, and the page goes hidden
/// (`document.visibilityState`). The hosted layer then shows nothing until the
/// renderer draws a new frame, which a renderer busy loading a chat or
/// streaming an agent's turn takes hundreds of ms to do. The chat's content
/// vanished and the window's glass showed through.
///
/// The child windows flip on their own while the cmux window stays visible
/// (another app's window over the panes but not over the whole window, an app
/// switch): in a NIGHTLY's flicker ring, 516 of 528 sub-second hides of a chat
/// page came with an occlusion flip of the cmux window's child windows (page
/// and divider panels) and none of the cmux window itself.
///
/// So an embedded page window answers both from its parent window, and a
/// parent's own flip is passed on to its embedded page windows, so Chromium
/// still hides a page whose cmux window is minimized, hidden or on another
/// Space. A covered cmux window is still on the active Space, so its pages
/// stay drawn, as Chromium's own windows' pages do. A page window that is not embedded, or not a child window yet
/// (a detached page, a page before it shows), keeps Chromium's answer. While such a window is not on screen as a
/// window (every in-tree page's, a hidden page's, a page's being created), AppKit's "on the active Space" is asked
/// once for all of them and kept (``ChromiumOffScreenPageSpace``): each read of AppKit's own is a wait for the window
/// server. A no is never kept: it is the answer of the window that asked.
nonisolated enum ChromiumPageWindowVisibility {
    static let occlusionSelector = #selector(getter: NSWindow.occlusionState)
    static let activeSpaceSelector = #selector(getter: NSWindow.isOnActiveSpace)

    static let parentSelector = #selector(getter: NSWindow.parent)
    static let visibleSelector = #selector(getter: NSWindow.isVisible)

    private typealias StateQuery = @convention(c) (AnyObject, Selector) -> UInt
    private typealias Query = @convention(c) (AnyObject, Selector) -> Bool
    private typealias ObjectQuery = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?

    /// `object`'s own implementation of `sel`, called as `type`. AppKit's getters are read through their
    /// implementations, as Chromium reads them: the swizzled getters run from AppKit and Chromium, not from Swift.
    private static func implementation<T>(of sel: Selector, in object: AnyObject, as type: T.Type) -> T? {
        // The method itself, not class_getMethodImplementation, which answers the forwarding stub for a missing one.
        class_getInstanceMethod(object_getClass(object), sel).map { unsafeBitCast(method_getImplementation($0), to: type) }
    }

    /// Overrides `occlusionState` and `isOnActiveSpace` on `pageClass` to
    /// answer the parent window's state while the window is an embedded child
    /// window, and the superclass's otherwise. Returns false (and changes
    /// nothing) when the fork's embedded getter is missing. Safe to call again.
    ///
    /// With `offScreen`, a page window that is not on screen as a window (``isOffScreenPage(_:)``) reads the
    /// superclass's yes from there, asked once for all of them; a no is asked by each window for itself. Without it
    /// every read asks the superclass.
    @discardableResult
    static func followParentWindow(_ pageClass: AnyClass, offScreen: ChromiumOffScreenPageSpace? = nil) -> Bool {
        let occlusionSel = occlusionSelector
        let spaceSel = activeSpaceSelector
        let parentSel = parentSelector
        let visibleSel = visibleSelector
        let embeddedSel = ChromiumPageWindowOcclusion.embeddedSelector
        guard let superclass = class_getSuperclass(pageClass),
              let inheritedOcclusion = class_getInstanceMethod(superclass, occlusionSel),
              let inheritedSpace = class_getInstanceMethod(superclass, spaceSel),
              let embeddedMethod = class_getInstanceMethod(pageClass, embeddedSel)
        else { return false }
        // The superclass's methods, not the class's own: a second install must not call itself.
        let ownOcclusion = unsafeBitCast(method_getImplementation(inheritedOcclusion), to: StateQuery.self)
        let ownSpace = unsafeBitCast(method_getImplementation(inheritedSpace), to: Query.self)
        let isEmbedded = unsafeBitCast(method_getImplementation(embeddedMethod), to: Query.self)
        let embeddingParent: (AnyObject) -> AnyObject? = { window in
            guard isEmbedded(window, embeddedSel) else { return nil }
            return implementation(of: parentSel, in: window, as: ObjectQuery.self)?(window, parentSel)?.takeUnretainedValue()
        }
        let occlusion: @convention(block) (AnyObject) -> UInt = { window in
            guard let parent = embeddingParent(window) else { return ownOcclusion(window, occlusionSel) }
            if Thread.isMainThread, let parentWindow = parent as? NSWindow {
                return MainActor.assumeIsolated { // main-proof: guarded by Thread.isMainThread above
                    ChromiumParentVisibilityCache.occlusionState(of: parentWindow)
                }
            }
            guard let state = implementation(of: occlusionSel, in: parent, as: StateQuery.self) else { return ownOcclusion(window, occlusionSel) }
            return state(parent, occlusionSel)
        }
        let space: @convention(block) (AnyObject) -> Bool = { window in
            guard let parent = embeddingParent(window) else {
                // Embedded with no parent window, or not embedded and not visible: not on screen as a window. AppKit's
                // yes is kept for all such windows; with none kept this window asks, and a no is its own alone.
                guard let offScreen, Thread.isMainThread,
                      isEmbedded(window, embeddedSel) || implementation(of: visibleSel, in: window, as: Query.self)?(window, visibleSel) == false
                else { return ownSpace(window, spaceSel) }
                if MainActor.assumeIsolated({ offScreen.keepsYes }) { return true } // main-proof: guarded by Thread.isMainThread above
                let asked = ownSpace(window, spaceSel)
                let asker = window as? NSWindow
                MainActor.assumeIsolated { offScreen.heard(asked, by: asker) } // main-proof: guarded by Thread.isMainThread above
                return asked
            }
            if Thread.isMainThread, let parentWindow = parent as? NSWindow {
                return MainActor.assumeIsolated { // main-proof: guarded by Thread.isMainThread above
                    ChromiumParentVisibilityCache.isOnActiveSpace(of: parentWindow)
                }
            }
            guard let onSpace = implementation(of: spaceSel, in: parent, as: Query.self) else { return ownSpace(window, spaceSel) }
            return onSpace(parent, spaceSel)
        }
        class_replaceMethod(pageClass, occlusionSel, imp_implementationWithBlock(occlusion),
                            method_getTypeEncoding(inheritedOcclusion))
        class_replaceMethod(pageClass, spaceSel, imp_implementationWithBlock(space), method_getTypeEncoding(inheritedSpace))
        return true
    }

    /// Whether `window` is an embedded page window (its class answers the fork's getter, and it says yes).
    static func isEmbeddedPage(_ window: NSWindow) -> Bool {
        let sel = ChromiumPageWindowOcclusion.embeddedSelector
        guard let method = class_getInstanceMethod(object_getClass(window), sel) else { return false }
        return unsafeBitCast(method_getImplementation(method), to: Query.self)(window, sel)
    }

    /// Whether `window` is one of Chromium's page windows, whatever its state (its class answers the fork's getter).
    static func isPage(_ window: NSWindow) -> Bool {
        class_getInstanceMethod(object_getClass(window), ChromiumPageWindowOcclusion.embeddedSelector) != nil
    }

    /// Whether `window` is a page window that is not on screen as a window: marked embedded with no parent window
    /// (an in-tree page's window, which is never ordered in; a hidden page's), or not embedded and not visible (a
    /// page being created). Such a window reads the kept yes (``ChromiumOffScreenPageSpace``).
    @MainActor static func isOffScreenPage(_ window: NSWindow) -> Bool {
        let sel = ChromiumPageWindowOcclusion.embeddedSelector
        guard let method = class_getInstanceMethod(object_getClass(window), sel) else { return false }
        let embedded = unsafeBitCast(method_getImplementation(method), to: Query.self)(window, sel)
        return embedded ? window.parent == nil : !window.isVisible
    }

    /// Posts an occlusion change for each embedded page window of `parent`, whose own occlusion changed: the page
    /// windows answer from it (``followParentWindow(_:offScreen:)``), and Chromium reads a window's state only on that
    /// window's own notification. Reads `parent`'s `occlusionState` and `isOnActiveSpace` once before notifying its
    /// embedded children so the fan-out issues O(1) WindowServer queries. Nothing for a page window's own flip.
    /// ``ChromiumWindowGuard``, which watches every window's occlusion, reports each flip here. `offScreen` hears of
    /// each one too: the flip of one of the app's own windows drops the yes it keeps for the page windows that are
    /// not on screen (``ChromiumOffScreenPageSpace/occlusionChanged(of:)``).
    @MainActor static func parentOcclusionChanged(
        _ parent: NSWindow, offScreen: ChromiumOffScreenPageSpace? = nil, post: ((NSWindow) -> Void)? = nil
    ) {
        offScreen?.occlusionChanged(of: parent)
        guard !isEmbeddedPage(parent) else { return }
        let children = (parent.childWindows ?? []).filter { isEmbeddedPage($0) }
        guard !children.isEmpty else {
            invalidateCachedState(for: parent)
            return
        }
        let entry = ChromiumParentVisibilityCache.entry(for: parent)
        entry.occlusionState = parent.occlusionState.rawValue
        entry.isOnActiveSpace = parent.isOnActiveSpace
        for child in children {
            if let post { post(child) } else { postOcclusionChange(of: child) }
        }
    }

    /// Drops `parent`'s cached visibility entry immediately (for same-turn state changes and tests).
    @MainActor static func invalidateCachedState(for parent: NSWindow) {
        ChromiumParentVisibilityCache.invalidate(for: parent)
    }

    /// Whether `parent` currently holds a cached visibility entry (tests).
    @MainActor static func hasCachedState(for parent: NSWindow) -> Bool {
        ChromiumParentVisibilityCache.hasCachedState(for: parent)
    }

    /// The active end-of-turn invalidation observer attached to `parent`, when cached (tests).
    @MainActor static func cachedObserver(for parent: NSWindow) -> CFRunLoopObserver? {
        ChromiumParentVisibilityCache.observer(for: parent)
    }

    /// AppKit's own notice of `window`'s occlusion change, which Chromium's window delegate observes.
    @MainActor static func postOcclusionChange(of window: NSWindow) {
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }
}
