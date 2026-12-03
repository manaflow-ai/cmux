import CoreGraphics
import Foundation

/// A plain shell's page holds whole rows only: the space between the top
/// inset (under the bar) and the bottom inset (the composer) is a whole
/// number of rows, and a scroll comes to rest on a row edge.
///
/// Before, the last row rested on the composer and the page's leftover
/// (under one row) landed at the top: the bottom of the scrollback row above
/// row 0 showed under the bar (Leo 2026-11-29: "there's an extra row above and
/// the thing clashes"). #70470 painted over that cut row with a scrim; here
/// no row is cut, so nothing paints over one. The leftover goes under the
/// last row, above the composer, where the Mac's own window keeps its
/// padding too. Leo 2026-12-01: the phone shows the grid the Mac sends,
/// scrolling line by line.
///
/// Flag (default off until real-phone tested): `CmuxMobileTerminalWholeRows`
/// in the app's defaults, or `-CmuxMobileTerminalWholeRows YES` at launch.
enum TerminalWholeRows {
    static let defaultsKey = "CmuxMobileTerminalWholeRows"

    /// Read once: layout and scroll callbacks ask per frame.
    static let isEnabled = UserDefaults.standard.bool(forKey: defaultsKey)

    /// Below this, a leftover is rounding noise, not a cut row.
    static let tolerance: CGFloat = 0.01

    /// The space under one row that a page `viewportHeight` tall, with these
    /// insets, leaves over (0 when it already holds whole rows, or holds none).
    static func leftover(viewportHeight: CGFloat, topInset: CGFloat, bottomInset: CGFloat, rowHeight: CGFloat) -> CGFloat {
        guard rowHeight > 0 else { return 0 }
        let visible = viewportHeight - topInset - bottomInset
        guard visible >= rowHeight else { return 0 }
        let rows = floor((visible + tolerance) / rowHeight)
        let left = visible - rows * rowHeight
        return left > tolerance ? left : 0
    }

    /// The bottom inset that leaves the page whole rows tall: the leftover
    /// joins the space above the composer, so at the bottom offset row 0 of
    /// the screen starts exactly at the top inset.
    static func bottomInset(viewportHeight: CGFloat, topInset: CGFloat, bottomInset: CGFloat, rowHeight: CGFloat) -> CGFloat {
        bottomInset + leftover(viewportHeight: viewportHeight, topInset: topInset, bottomInset: bottomInset, rowHeight: rowHeight)
    }

    /// Where a scroll comes to rest: the nearest offset whose row at the top
    /// inset starts on its edge (rows start at multiples of `rowHeight` in the
    /// document), within the page's range. With `bottomInset(...)` the bottom
    /// offset is itself a row edge, so the end stays reachable.
    static func snappedOffset(_ offsetY: CGFloat, topInset: CGFloat, rowHeight: CGFloat, maxOffsetY: CGFloat) -> CGFloat {
        let minOffsetY = -topInset
        guard rowHeight > 0, maxOffsetY > minOffsetY else { return min(max(offsetY, minOffsetY), max(minOffsetY, maxOffsetY)) }
        if offsetY >= maxOffsetY - tolerance { return maxOffsetY }
        if offsetY <= minOffsetY + tolerance { return minOffsetY }
        let atInset = offsetY + topInset
        let snapped = (atInset / rowHeight).rounded() * rowHeight - topInset
        return min(max(snapped, minOffsetY), maxOffsetY)
    }
}
