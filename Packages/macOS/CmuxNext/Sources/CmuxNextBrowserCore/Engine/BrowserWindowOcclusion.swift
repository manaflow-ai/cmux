public import AppKit
import CmuxNextWakeups
public import Foundation

/// Implemented by a window that has its own native overlays taking the
/// mouse over its content (split dividers, the screen switcher). Pages that
/// are child windows (`.childWindow`) leave those rects uncovered: they are
/// masked there and the mouse goes to the window.
@MainActor
public protocol BrowserWindowOcclusionProviding: AnyObject {
    /// Rects in window coordinates.
    var browserOcclusionRectsInWindow: [CGRect] { get }
}

extension Notification.Name {
    /// Post (object: the `NSWindow`) to make every child-window page of that
    /// window re-apply its geometry, clip and occlusion: when
    /// ``BrowserWindowOcclusionProviding/browserOcclusionRectsInWindow``
    /// changes, and after the window moved or resized by any means (drag,
    /// Accessibility clients such as Rectangle, display or Space changes,
    /// fullscreen, deminiaturize).
    /// A page only re-applies when something it reads changed since the fork last read it, unless
    /// the post's `userInfo` has ``browserPagesForceUpdateKey`` true.
    public static let browserChildWindowPagesNeedUpdate = browserChildWindowPagesNeedUpdateName
}

/// `userInfo` key of ``Foundation/Notification/Name/browserChildWindowPagesNeedUpdate``: true makes every
/// page re-apply even where nothing it reads changed (a page window that something other than the fork
/// moved, such as an Accessibility client, goes back over its host).
public let browserPagesForceUpdateKey = browserPagesForceUpdateKeyName

/// `userInfo` key of ``Foundation/Notification/Name/browserChildWindowPagesNeedUpdate``: true when the request comes
/// from a layout motion frame that moved panes or divider lines and changed no clip shape (no strip clip, corner or
/// padding change). A page whose rect in its window, window frame, scale, hidden state, own occlusion and the window's
/// occluders over it are as the fork last read them then works out no geometry (HOT PATH AUDIT frames, cef-geometry).
public let browserPagesGeometryOnlyKey = browserPagesGeometryOnlyKeyName
