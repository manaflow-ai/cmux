import CoreGraphics

/// How far down the embedded page's status scrim reaches, and where it fades.
///
/// The scrim covers the page from its top to the top inset (`insets.top`): the
/// bar's bottom plus the 8 pt gap under it. A shell at rest sits on the bottom
/// offset: its last row rests on the composer, so the page is rarely a whole
/// number of rows tall and the leftover lands at the top. There, the bottom few
/// points of the scrollback row above row 0 showed just under the bar, at rest:
/// an extra row above the terminal that clashed with the bar (Leo 2026-11-29:
/// "there's an extra row above and the thing clashes"). At rest the scrim
/// reaches down to the first whole row and is solid; while scrolled it keeps
/// its 18 pt fade, so rows scrolled up under the bar fade (R1-5).
enum TerminalStatusScrim {
    /// The fade's length at the scrim's bottom while the page is scrolled.
    static let fadeLength: CGFloat = 18

    struct Shape: Equatable {
        /// The scrim's height from the page top.
        var height: CGFloat
        /// The gradient's stops for its colors [solid, solid, clear].
        var locations: [Double]
    }

    /// - Parameters:
    ///   - topInset: the page's top inset (where row 0 rests).
    ///   - contentYAtInset: the document's y at the top inset (rows start at multiples of `rowHeight`).
    ///   - rowHeight: one row's height.
    ///   - resting: the page sits on its bottom offset (a shell at rest).
    ///   - wholeRows: the page holds whole rows (`TerminalWholeRows`): no row
    ///     is cut at the inset, so at rest the scrim stays at the inset, solid,
    ///     and never reaches over a row.
    static func shape(topInset: CGFloat, contentYAtInset: CGFloat, rowHeight: CGFloat, resting: Bool,
                      wholeRows: Bool = false) -> Shape {
        guard resting else { return Shape(height: topInset, locations: faded(height: topInset)) }
        var height = topInset
        if !wholeRows, rowHeight > 0, contentYAtInset > 0 {
            let into = contentYAtInset.truncatingRemainder(dividingBy: rowHeight)
            if into > 0.5, into < rowHeight - 0.5 { height += rowHeight - into }
        }
        return Shape(height: height, locations: [0, 1, 1])
    }

    private static func faded(height: CGFloat) -> [Double] {
        height > fadeLength ? [0, Double((height - fadeLength) / height), 1] : [0, 0.75, 1]
    }
}
