#if os(iOS)
import CmuxMobileDesign
import CoreGraphics

/// The compose button's size and place, and the task capsule's beside it: as large as the tab bar's
/// Search button and in line with it (Aziz, 2026-12-22). Over the button (a phone's bar under the
/// list) they share a center line down the screen; beside it (the bar on a rail at the list's side)
/// they share one across it; with Search under another column only the size is shared.
struct ComposeRowLayout: Equatable {
    /// The button's diameter and the capsule's height.
    var size: CGFloat = 62
    /// The row's distance to the list's sides.
    var side: CGFloat = CmuxMobileTheme.standard.metrics.sideMargin
    /// The row's distance to the bottom of the list's room (its safe area). Negative beside a rail
    /// whose Search button reaches below it.
    var bottom: CGFloat = Self.gap

    /// The row's gap above a tab bar.
    static let gap: CGFloat = 12
    /// A touch target's least size.
    static let minSize: CGFloat = 44
    /// The farthest the row leaves its usual place to line up. Search farther off than this is not
    /// beside or under the button.
    static let reach: CGFloat = 40

    init() {}

    /// The row in the list's `room`, with Search at `search`, both in the window's coordinates.
    init(search: CGRect?, room: CGRect, leftToRight: Bool = true) {
        guard let search else { return }
        size = Self.size(search)
        if search.midY > room.maxY - Self.gap, room.minX < search.midX, search.midX < room.maxX {
            let side = (leftToRight ? room.maxX - search.midX : search.midX - room.minX) - size / 2
            if side >= 0, abs(side - self.side) <= Self.reach { self.side = side }
        } else if search.minX >= room.maxX || search.maxX <= room.minX {
            let bottom = room.maxY - search.midY - size / 2
            if abs(bottom - self.bottom) <= Self.reach { self.bottom = bottom }
        }
    }

    private static func size(_ search: CGRect) -> CGFloat { max(search.width, minSize) }

    /// What the list under the row leaves free below its last row, so that row scrolls clear of it.
    static func room(search: CGRect?) -> CGFloat {
        (search.map(size) ?? ComposeRowLayout().size) + gap
    }
}
#endif
