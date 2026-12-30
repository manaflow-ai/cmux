#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where New Message's list under To: starts and ends its rows. The list runs from the sheet's
/// top to the keyboard, under the title, To: (and the refusal line under it) and the message bar,
/// so its rows scroll under them into UIKit's scroll edge effect; these insets put the first row
/// `gap` under the top bar and the last one on the message bar, as Messages' list rests.
public struct ComposeListInsets: Equatable {
    /// The rows start this far under To: (or the refusal line).
    public static let gap: CGFloat = 8

    public var top: CGFloat
    public var bottom: CGFloat

    /// `list` is the list's frame, `topBarBottom` the bottom of To: (or of the refusal line while
    /// it shows) and `bottomBarTop` the top of the message bar, nil while it hides (the rows then
    /// run to the list's own bottom, the keyboard), all in one coordinate space.
    public init(list: CGRect, topBarBottom: CGFloat, bottomBarTop: CGFloat?) {
        top = max(0, topBarBottom + Self.gap - list.minY)
        bottom = bottomBarTop.map { max(0, list.maxY - $0) } ?? 0
    }
}
