#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// One horizontal inset per physical side, each read from its own edge: a
/// layout never reuses the left value for the right (or the leading margin
/// for the trailing side).
///
/// iPhone Duo puts a vertical system bar (status bar, camera, system bars)
/// about 84 pt wide on one side: the trailing edge of the closed display and
/// of the inner display in landscape, the leading edge of the left app in
/// Split View. It arrives as a safe-area inset on that side alone, and can
/// appear or move with no size change. On a regular iPhone in portrait both
/// side insets are 0 and both layout margins are the same system margin, so
/// a layout fed `.zero` (or equal margins) is exactly the one it had before.
///
/// The values are physical (UIKit's `safeAreaInsets.left` and `.right`,
/// `layoutMargins.left` and `.right`), like the frames they place.
public struct ConversationSideInsets: Hashable, Sendable {
    public var left: CGFloat
    public var right: CGFloat

    public init(left: CGFloat, right: CGFloat) {
        self.left = left
        self.right = right
    }

    public static let zero = ConversationSideInsets(left: 0, right: 0)

    /// The same inset on both sides (a regular iPhone's system margin).
    public static func uniform(_ inset: CGFloat) -> ConversationSideInsets {
        ConversationSideInsets(left: inset, right: inset)
    }

    /// What a width loses to both sides together.
    public var horizontal: CGFloat { left + right }

    /// `rect` without the two sides; its vertical extent is unchanged.
    public func inset(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + left, y: rect.minY, width: max(0, rect.width - left - right), height: rect.height)
    }

    /// The safe band of a view `width` wide: the part outside both insets.
    public func band(width: CGFloat) -> (minX: CGFloat, width: CGFloat) {
        (left, max(0, width - left - right))
    }

    /// The centre of that band.
    public func midX(width: CGFloat) -> CGFloat {
        left + max(0, width - left - right) / 2
    }
}

/// The transcript's columns, from each side's own layout margin (the system
/// margin plus that side's safe-area inset): incoming rows start on the left
/// margin, outgoing rows end on the right one, and every balloon is sized
/// against the width between the two. `MessageCellLayout` places rows with
/// these; with equal margins they are the single `margin` it used before.
public struct ConversationTranscriptColumns: Equatable, Sendable {
    /// The transcript's full width (rows and their backgrounds span it).
    public var width: CGFloat
    /// Each side's layout margin.
    public var margins: ConversationSideInsets

    public init(width: CGFloat, margins: ConversationSideInsets) {
        self.width = width
        self.margins = margins
    }

    /// Between the margins: what Messages sizes every balloon against.
    public var available: CGFloat { width - margins.left - margins.right }

    /// An incoming body's leading edge, after a group's avatar column.
    public func incomingBodyLeading(avatarColumn: CGFloat) -> CGFloat { margins.left + avatarColumn }

    /// An outgoing body's trailing edge; a failed message keeps `reserve`
    /// for its badge.
    public func outgoingBodyTrailing(reserve: CGFloat = 0) -> CGFloat { width - margins.right - reserve }

    /// A balloon whose body is `bodyWidth` wide, its tail (`tailWidth`) on the
    /// sender's side, as `MessageCellLayout` places it.
    public func bubbleFrame(bodyWidth: CGFloat, tailWidth: CGFloat, isOutgoing: Bool, avatarColumn: CGFloat = 0, reserve: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 40) -> CGRect {
        isOutgoing
            ? CGRect(x: outgoingBodyTrailing(reserve: reserve) - bodyWidth, y: y, width: bodyWidth + tailWidth, height: height)
            : CGRect(x: incomingBodyLeading(avatarColumn: avatarColumn) - tailWidth, y: y, width: bodyWidth + tailWidth, height: height)
    }

    /// The "Not Delivered" badge (24 pt) beside a failed outgoing message.
    public func failedBadgeX(size: CGFloat = 24) -> CGFloat { width - margins.right - size }

    /// A centred row's label (dates, notices, system events): `sideInset`
    /// from each edge of the safe band, so it centres on what is visible.
    public static func centeredLabelFrame(width: CGFloat, safe: ConversationSideInsets, sideInset: CGFloat, y: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: safe.left + sideInset, y: y, width: width - safe.left - safe.right - 2 * sideInset, height: height)
    }

    /// Select mode's check circle: 10 pt in from the safe left edge while
    /// selecting, 30 pt past it (hidden, so it slides in) otherwise.
    public static func selectionCircleX(selecting: Bool, safeLeft: CGFloat) -> CGFloat {
        safeLeft + (selecting ? 10 : -30)
    }
}

/// Messages' select-mode bar: Delete at the left edge and Forward at the
/// right, each `centerInset` from its own side of the safe band.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationSelectionBarGeometry {
    public static func buttonFrames(width: CGFloat, size: CGFloat, centerInset: CGFloat, safe: ConversationSideInsets) -> (leading: CGRect, trailing: CGRect) {
        let inset = centerInset - size / 2
        return (
            CGRect(x: safe.left + inset, y: 0, width: size, height: size),
            CGRect(x: width - safe.right - inset - size, y: 0, width: size, height: size)
        )
    }
}
