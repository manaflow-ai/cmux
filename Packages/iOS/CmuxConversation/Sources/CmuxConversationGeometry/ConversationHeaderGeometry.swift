#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// The conversation header's static layout, as iOS 26.5 and 27.0 Messages
/// draw it on iPhone (the two releases agree). Frames were read from
/// MobileSMS's view tree in the simulators (iPhone 17 Pro, 402 pt, and
/// iPhone 17 Pro Max, 440 pt) and the unread capsule from a dark-mode
/// iPhone 17 Pro Max screenshot of real Messages.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationHeaderGeometry {
    /// The back and trailing circles.
    public static let buttonSize: CGFloat = 44

    /// The back and trailing buttons sit on the navigation bar's layout
    /// margin: 16 pt on a 402 pt iPhone, 20 pt on a 440 pt one (the system
    /// minimum layout margin). Never tighter than 16.
    public static func sideMargin(layoutMargin: CGFloat) -> CGFloat {
        max(16, layoutMargin)
    }

    /// The avatar and name pill's centre x: the middle of the header's safe
    /// band, so they centre on what is visible beside an iPhone Duo's
    /// vertical system bar (on one side only). The header's middle on an
    /// iPhone in portrait.
    public static func centerX(midX: CGFloat, safe: ConversationSideInsets) -> CGFloat {
        midX + (safe.left - safe.right) / 2
    }

    /// The widest the name pill may grow, centred on `centerX`: it keeps 60 pt
    /// clear of each side's button margin (`leftMargin`, `rightMargin`), as
    /// far as the nearer side allows. `width - 2 * (margin + 60)` with equal
    /// margins and the pill in the middle.
    public static func namePillCap(width: CGFloat, centerX: CGFloat, leftMargin: CGFloat, rightMargin: CGFloat) -> CGFloat {
        centeredCap(width: width, centerX: centerX, leftMargin: leftMargin, rightMargin: rightMargin, clearance: 60)
    }

    /// The widest a run centred on `centerX` may be while it stays
    /// `clearance` clear of each side's margin: `width - 2 * (margin +
    /// clearance)` with equal margins and the run in the middle.
    public static func centeredCap(width: CGFloat, centerX: CGFloat, leftMargin: CGFloat, rightMargin: CGFloat, clearance: CGFloat) -> CGFloat {
        if leftMargin == rightMargin, centerX == width / 2 { return width - 2 * (leftMargin + clearance) }
        return 2 * min(centerX - (leftMargin + clearance), width - (rightMargin + clearance) - centerX)
    }

    // MARK: Group cluster

    /// A group's first three other members on the header's 60 pt disc,
    /// largest first, measured on a real iPhone 17 Pro Max (iOS 26.4): the
    /// discs sit about 2 pt apart and never overlap.
    public static let groupClusterSlots: [CGRect] = [
        CGRect(x: 22.0 / 3, y: 22.0 / 3, width: 85.0 / 3, height: 85.0 / 3),
        CGRect(x: 34, y: 73.0 / 3, width: 65.0 / 3, height: 65.0 / 3),
        CGRect(x: 52.0 / 3, y: 112.0 / 3, width: 52.0 / 3, height: 52.0 / 3),
    ]

    /// The cluster's slots scaled onto `square` (the details page's 80 pt
    /// disc draws the same arrangement as the header's 60 pt one).
    public static func groupClusterSlots(in square: CGRect) -> [CGRect] {
        let k = square.width / 60
        return groupClusterSlots.map {
            CGRect(x: square.minX + $0.minX * k, y: square.minY + $0.minY * k, width: $0.width * k, height: $0.height * k)
        }
    }

    /// The cluster's discs are drawn bare; with the gaps no ring separates
    /// them.
    public static let groupClusterRingWidth: CGFloat = 0

    // MARK: Name

    /// The name capsule's bold type for the headline size Dynamic Type asks
    /// for (17 pt at Large), never smaller than at Large and held at 21 pt
    /// from XXL up.
    public static func namePointSize(scaled: CGFloat) -> CGFloat {
        min(max(scaled, 17), 21)
    }

    // MARK: Unread count in the back capsule

    /// The count is SF 12 medium (its "379" ink is 20.3 x 9 pt in Messages).
    public static let unreadFontSize: CGFloat = 12
    /// The light pill is 19 pt tall, 12.67 pt below the capsule's top.
    public static let unreadPillHeight: CGFloat = 19
    /// The pill starts 34.33 pt into the capsule ...
    public static let unreadPillLeading: CGFloat = 103.0 / 3
    /// ... and the capsule ends 17 pt after it.
    public static let unreadPillTrailing: CGFloat = 17
    /// Text inset on each side of the count's label inside the pill ("379",
    /// a 23 pt label, sits in a 34.67 pt pill).
    public static let unreadPillPadding: CGFloat = 35.0 / 6
    /// With a count the chevron moves 1.67 pt toward the leading edge.
    public static let unreadChevronShift: CGFloat = -5.0 / 3

    /// Pill width for a count whose label is `textWidth` wide; a single
    /// digit gets a circle.
    public static func unreadPillWidth(textWidth: CGFloat) -> CGFloat {
        max(unreadPillHeight, textWidth + 2 * unreadPillPadding)
    }

    /// The back capsule's width: a 44 pt circle without a count.
    public static func backWidth(unreadTextWidth: CGFloat?) -> CGFloat {
        guard let unreadTextWidth else { return buttonSize }
        return unreadPillLeading + unreadPillWidth(textWidth: unreadTextWidth) + unreadPillTrailing
    }

    /// The pill's frame inside the back capsule.
    public static func unreadPillFrame(textWidth: CGFloat) -> CGRect {
        CGRect(x: unreadPillLeading, y: (buttonSize - unreadPillHeight) / 2 + 1.0 / 6,
               width: unreadPillWidth(textWidth: textWidth), height: unreadPillHeight)
    }

    /// Messages centers the back chevron 1/3 pt below the circle's middle.
    public static let backChevronDrop: CGFloat = 1.0 / 3

    /// A layer shadow: black at `opacity`, blurred by `radius`, moved by
    /// `offset`, cast by a circle of `pathDiameter` at the layer origin.
    public struct AvatarShadow: Equatable, Sendable {
        public let opacity: Float
        public let radius: CGFloat
        public let offset: CGSize
        public let pathDiameter: CGFloat
    }

    /// ChatKit's CKAvatarButton shadow (iOS 27.0): black 30 %, radius 3,
    /// offset (5, 10), a 50 pt circle at the origin, so it hides behind the
    /// 60 pt photo but for a faint lower-right rim. UIKit's zoom morph carries
    /// the source's shadow; a source without one closes the details as a
    /// frosted glass card with a wide shadow, which Messages never shows.
    public static let avatarShadow = AvatarShadow(opacity: 0.3, radius: 3, offset: CGSize(width: 5, height: 10), pathDiameter: 50)
}

extension ConversationHeaderGeometry {
    /// Landscape iPhone (compact height). Messages (iOS 27.0, iPhone 17 Pro
    /// Max) shrinks its bar to 54 pt starting 24 pt down (the window's safe
    /// top is 0 there) and seats a 44 pt avatar with the bold name inline to
    /// its right, no capsule: name 12 pt after the avatar, the compact
    /// chevron 4 pt after the name, 8 pt of trailing padding, the group
    /// centered and on the avatar's center line.
    public struct CompactLayout: Equatable, Sendable {
        public var barTop: CGFloat
        public var barHeight: CGFloat
        public var avatar: CGRect
        public var name: CGRect
        public var chevron: CGRect
    }

    public static let compactBarTop: CGFloat = 24
    public static let compactBarHeight: CGFloat = 54
    public static let compactAvatarSize: CGFloat = 44
    public static let compactNameGap: CGFloat = 12
    public static let compactChevronGap: CGFloat = 4
    public static let compactTrailingPadding: CGFloat = 8

    /// `centerX`: where the avatar and name centre (the safe band's middle,
    /// `centerX(midX:safe:)`); the bar's middle when nil.
    public static func compactLayout(width: CGFloat, safeTop: CGFloat, nameSize: CGSize, chevronSize: CGSize, centerX: CGFloat? = nil) -> CompactLayout {
        let top = max(safeTop, compactBarTop)
        let groupWidth = compactAvatarSize + compactNameGap + nameSize.width + compactChevronGap + chevronSize.width + compactTrailingPadding
        let avatar = CGRect(x: (centerX ?? width / 2) - groupWidth / 2, y: top, width: compactAvatarSize, height: compactAvatarSize)
        let name = CGRect(x: avatar.maxX + compactNameGap, y: avatar.midY - nameSize.height / 2, width: nameSize.width, height: nameSize.height)
        let chevron = CGRect(x: name.maxX + compactChevronGap, y: avatar.midY - chevronSize.height / 2, width: chevronSize.width, height: chevronSize.height)
        return CompactLayout(barTop: top, barHeight: compactBarHeight, avatar: avatar, name: name, chevron: chevron)
    }
}

extension ConversationHeaderGeometry {
    /// iPhone Duo, wherever the system puts the bars in its vertical bar (the cover display, and
    /// the inner one turned): Messages moves Back into that bar and seats the conversation's
    /// header in the top-leading corner, a 44 pt avatar with the bold name and the compact
    /// chevron inline to its right, no capsule. Read off Messages on a real iPhone Duo's cover
    /// display (466 x 678 pt, @3x): avatar {20, 26, 44, 44}, the name's ink 13.33 pt after it on
    /// the avatar's centre line, the chevron's ink 7.67 pt after the name's.
    public static let leadingAvatarSize: CGFloat = 44
    public static let leadingAvatarTop: CGFloat = 26
    public static let leadingMargin: CGFloat = 20
    public static let leadingNameGap: CGFloat = 40.0 / 3
    /// Between the name label's frame and the chevron image's: the image's ink starts 2.33 pt into
    /// it, so the inks are Messages' 7.67 pt apart.
    public static let leadingChevronGap: CGFloat = 16.0 / 3
    /// The transcript starts this far under the avatar.
    public static let leadingBottomGap: CGFloat = 8

    /// - Parameters:
    ///   - top: the top the header lays out from (its safe top less any host bar's lift).
    ///   - leading: where the row starts: the safe area's leading edge, or past the header's own
    ///     Back when no host bar carries it.
    ///   - trailingLimit: the right-most x the chevron may reach (the safe area's trailing edge
    ///     less the margin): a long name is cut to fit.
    public static func leadingLayout(top: CGFloat, leading: CGFloat, trailingLimit: CGFloat,
                                     nameSize: CGSize, chevronSize: CGSize) -> CompactLayout {
        let avatar = CGRect(x: leading, y: top + leadingAvatarTop, width: leadingAvatarSize, height: leadingAvatarSize)
        let nameX = avatar.maxX + leadingNameGap
        let room = max(0, trailingLimit - nameX - leadingChevronGap - chevronSize.width)
        let name = CGRect(x: nameX, y: avatar.midY - nameSize.height / 2, width: min(nameSize.width, room), height: nameSize.height)
        let chevron = CGRect(x: name.maxX + leadingChevronGap, y: avatar.midY - chevronSize.height / 2,
                             width: chevronSize.width, height: chevronSize.height)
        return CompactLayout(barTop: avatar.minY, barHeight: avatar.height, avatar: avatar, name: name, chevron: chevron)
    }

    /// The header's bottom, below the top it lays out from, in the leading layout.
    public static var leadingHeight: CGFloat { leadingAvatarTop + leadingAvatarSize + leadingBottomGap }
}
