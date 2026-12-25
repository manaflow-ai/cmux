/// Why a ``GlassMenu`` closed.
public enum GlassMenuCloseReason: Sendable, Equatable {
    /// A menu item was chosen.
    case itemPicked
    /// Dismissed by Escape (or Cancel).
    case escape
    /// Closed programmatically by the menu's owner (such as toggling its anchor button).
    case programmatic
    /// Dismissed by a click outside the menu.
    case outsideClick
    /// Dismissed because the menu lost keyboard focus (for example Cmd-L/Cmd-F/Cmd-T or another window).
    case lostKeys
    /// Dismissed because the app deactivated or the owning window moved, resized, minimized, or closed.
    case window

    /// Whether closing for this reason should return keyboard focus to the view that held it before opening.
    public var restoresPriorFocus: Bool {
        switch self {
        case .itemPicked, .escape, .programmatic: true
        case .outsideClick, .lostKeys, .window: false
        }
    }

    init(_ hostReason: NativePopupDismissReason) {
        switch hostReason {
        case .escape: self = .escape
        case .outsideClick: self = .outsideClick
        case .lostKeys: self = .lostKeys
        case .window: self = .window
        }
    }
}
