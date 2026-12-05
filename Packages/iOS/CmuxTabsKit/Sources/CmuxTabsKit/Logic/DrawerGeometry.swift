import CoreGraphics

/// Where the tab drawer (`PageMenu`) sits when it is open, measured from Slack's channel menu
/// (recording 2026-12-04, 402 pt screen): a card 8 pt in from each side, whose top is the top of
/// the header pill it grew from. On a wide screen (a phone turned sideways, an iPad) it keeps a
/// readable width, centered on the pill, and stays clear of the notch and the home indicator.
struct DrawerGeometry: Equatable {
    /// The card's distance from the screen's (safe) edges.
    static let inset: CGFloat = 8
    /// The widest the card gets: a landscape phone does not stretch its rows across the screen.
    static let maxWidth: CGFloat = 520
    /// The header row's smallest height (the pill's own height when it is taller).
    static let minHeader: CGFloat = 52

    var frame: CGRect

    /// - Parameters:
    ///   - anchor: the pill (or bar capsule) the card grows from, in screen points.
    ///   - screen: the screen's size.
    ///   - safeLeading, safeTrailing: horizontal safe-area insets (the notch, in landscape).
    ///   - contentHeight: the height the whole card wants.
    ///   - topLimit: the card never rises above this y.
    ///   - bottomLimit: a card that drops down from a top bar ends at or above this y; nil: it
    ///     grows up from a bottom bar's capsule.
    static func make(anchor: CGRect, screen: CGSize, safeLeading: CGFloat = 0, safeTrailing: CGFloat = 0,
                     contentHeight: CGFloat, topLimit: CGFloat, bottomLimit: CGFloat?) -> DrawerGeometry {
        let minX = safeLeading + inset
        let maxX = screen.width - safeTrailing - inset
        let width = max(1, min(maxWidth, maxX - minX))
        let x = max(minX, min(anchor.midX - width / 2, maxX - width))
        if let bottomLimit {
            let top = max(topLimit, anchor.minY)
            let height = max(1, min(contentHeight, bottomLimit - top))
            return DrawerGeometry(frame: CGRect(x: x, y: top, width: width, height: height))
        }
        let bottom = anchor.maxY
        let height = max(1, min(contentHeight, bottom - topLimit))
        return DrawerGeometry(frame: CGRect(x: x, y: bottom - height, width: width, height: height))
    }

    /// The first group's leading rows that become the quick-action buttons (Slack's Add, Move,
    /// Search): at most three, and only when the first group has more rows than that, so the
    /// list under them is never empty of its group.
    static func quickCount(firstGroup count: Int) -> Int { count > 3 ? 3 : 0 }
}
