public import CmuxNextDesignTokens

/// How every toast arrives, restacks and leaves (Debug Settings > Toasts, "Motion"). Lawrence, 2026-12-03, on
/// menus and dropdowns: "no animations on appear, but yes fade away animation ... match durations and easing
/// of macOS"; then "we need to redesign the toasts as well". ``menus`` is that rule for toasts: a toast is in
/// its slot on its first frame, a toast below it leaving moves it to its new slot in one frame, and it leaves
/// with the menus' measured fade (``MenuDismissMotion``: opacity only, 225 ms). ``style`` keeps each style's
/// own motion (``CmuxToastEntrance``: rise, pop or slide, on springs).
public nonisolated enum CmuxToastMotionRule: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// As menus: in one frame, out with the measured macOS menu fade.
    case menus
    /// The style's own entrance and exit (``CmuxToastLook/entrance``).
    case style

    public var tunableTitle: String {
        switch self {
        case .menus: "Like menus: in at once, out with the macOS menu fade"
        case .style: "Each style's own: rise, pop or slide"
        }
    }
}
