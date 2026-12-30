/// Why a ``NativePopupHost`` dismissed itself (never set by an explicit ``NativePopupHost/hide(restoreParentKey:)``).
public enum NativePopupDismissReason: String, Sendable, Equatable {
    /// Escape in the popup panel.
    case escape
    /// A mouse press outside the popup (and outside ``NativePopupHost/keepsOpen``).
    case outsideClick = "outside"
    /// The popup panel lost the keys (a shortcut like Cmd-L/Cmd-F/Cmd-T or another window took focus).
    case lostKeys
    /// The app deactivated or the owning window moved, resized, minimized, or closed.
    case window

    /// Legacy string label consumed by ``DeclarativePopupHost``.
    var legacyLabel: String { self == .escape ? "escape" : "outside" }

    /// Whether dismissing for this reason should return key-window focus to the parent window.
    public var restoresPriorFocus: Bool { self == .escape }
}
