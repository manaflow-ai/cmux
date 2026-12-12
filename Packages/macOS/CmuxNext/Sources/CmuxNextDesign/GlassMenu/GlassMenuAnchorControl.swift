public import AppKit

/// A control whose press opens a ``GlassMenu`` and keeps the mouse until release, as an `NSMenu`
/// pop-up button does: it draws pressed while the menu shows (`isMenuOpen`) and forwards a held
/// press's drags and release (`holdsPress`) to `pressTracker`.
@MainActor
public protocol GlassMenuAnchorControl: AnyObject {
    /// Whether the press that opened the menu is still held.
    var holdsPress: Bool { get }
    /// Draws the control pressed while its menu is open.
    var isMenuOpen: Bool { get set }
    /// Receives `leftMouseDragged` and `leftMouseUp` while `holdsPress` is true.
    var pressTracker: ((NSEvent) -> Void)? { get set }
}
