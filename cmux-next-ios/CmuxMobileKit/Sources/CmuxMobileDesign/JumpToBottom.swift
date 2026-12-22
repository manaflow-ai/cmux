import CoreGraphics

/// Whether a transcript's jump-to-bottom control shows (verify/jump-button.md).
///
/// Distances come from the offset clamped to the scrollable range, so the
/// rubber band never counts: pulling an empty or short chat down moved the
/// offset 100+ pt above the top, which read as "100 pt from the bottom" and
/// flashed the button over the composer (user recording, iOS 27 device).
/// It shows past `showDistance` and hides inside `hideDistance`, so jitter
/// near the threshold never toggles it, and an interactive keyboard
/// dismissal (the finger pulling the keyboard down) never brings it up.
public struct JumpToBottomVisibility: Equatable, Sendable {
    public static let showDistance: CGFloat = 120
    public static let hideDistance: CGFloat = 48
    /// For a control drawn over the terminal's rows, which moves nothing as it comes and goes: it
    /// answers the scroll at once, about a row away from the bottom.
    public static let overlayShowDistance: CGFloat = 20
    public static let overlayHideDistance: CGFloat = 8

    public private(set) var isShown: Bool

    public init(isShown: Bool = false) {
        self.isShown = isShown
    }

    /// The distance from the bottom that counts: the offset clamped to
    /// `minOffsetY...maxOffsetY` (top inset to the newest turn).
    public static func distance(offsetY: CGFloat, minOffsetY: CGFloat, maxOffsetY: CGFloat) -> CGFloat {
        let top = min(minOffsetY, maxOffsetY)
        return maxOffsetY - min(max(offsetY, top), maxOffsetY)
    }

    /// Updates `isShown` for a scroll position and returns it.
    @discardableResult
    public mutating func update(offsetY: CGFloat, minOffsetY: CGFloat, maxOffsetY: CGFloat,
                                keyboardDragging: Bool = false, showDistance: CGFloat = Self.showDistance,
                                hideDistance: CGFloat = Self.hideDistance) -> Bool {
        isShown = Self.next(isShown: isShown, offsetY: offsetY, minOffsetY: minOffsetY, maxOffsetY: maxOffsetY,
                            keyboardDragging: keyboardDragging, showDistance: showDistance, hideDistance: hideDistance)
        return isShown
    }

    public static func next(isShown: Bool, offsetY: CGFloat, minOffsetY: CGFloat, maxOffsetY: CGFloat,
                            keyboardDragging: Bool = false, showDistance: CGFloat = Self.showDistance,
                            hideDistance: CGFloat = Self.hideDistance) -> Bool {
        let away = distance(offsetY: offsetY, minOffsetY: minOffsetY, maxOffsetY: maxOffsetY)
        if isShown { return away > hideDistance }
        if keyboardDragging { return false }
        return away > showDistance
    }

    /// The terminal's Jump to bottom row (CMUX-10), centered above the
    /// composer like the agent chat's jump circle: only in scroll mode (a
    /// full-screen app on the alternate screen owns its scrolling), and never
    /// when Settings → Terminal → Jump to Bottom Button is off.
    public static func showsInTerminal(scrolledUp: Bool, isTUI: Bool, enabled: Bool) -> Bool {
        enabled && scrolledUp && !isTUI
    }
}
