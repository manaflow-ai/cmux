#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation
#endif

/// The geometry of a stack's count badge (`StackCountBadge`): "▢ 3 ⌄" at the
/// front card's top leading corner, 6 pt in and 4 pt down, across from the
/// card's close button. Pure, so the clearance tests measure what the grid draws.
enum StackBadgeMetrics {
    /// From the card's top leading corner to the badge's.
    static let inset = CGSize(width: 6, height: 4)
    static let height: CGFloat = 22
    /// The badge's narrowest width (one or two digits).
    static let minWidth: CGFloat = 46
    static let iconWidth: CGFloat = 12
    static let chevronWidth: CGFloat = 10
    static let spacing: CGFloat = 3
    static let horizontalPadding: CGFloat = 7
    /// Width of one digit or "+" at 11 pt semibold with monospaced digits.
    static let glyphWidth: CGFloat = 7
    /// Tap room around the badge (its button is this much larger on each side).
    static let hitPad: CGFloat = 4
    /// The card's close button: a 30 pt square at the top trailing corner.
    static let closeSide: CGFloat = 30
    /// Clear space the badge keeps from the close button.
    static let closeClearance: CGFloat = 4

    /// The count as the badge shows it: past 99 it reads "99+".
    static func label(count: Int) -> String { count > 99 ? "99+" : "\(max(0, count))" }

    static func size(count: Int) -> CGSize {
        let text = CGFloat(label(count: count).count) * glyphWidth
        let width = horizontalPadding * 2 + iconWidth + spacing + text + spacing + chevronWidth
        return CGSize(width: max(minWidth, width.rounded(.up)), height: height)
    }

    /// The badge's frame for a front card at `card` (same coordinates).
    static func rect(onCard card: CGRect, count: Int) -> CGRect {
        CGRect(origin: CGPoint(x: card.minX + inset.width, y: card.minY + inset.height), size: size(count: count))
    }

    /// The card's close button frame (`TabCard`).
    static func closeRect(onCard card: CGRect) -> CGRect {
        CGRect(x: card.maxX - closeSide, y: card.minY, width: closeSide, height: closeSide)
    }
}
