import SwiftUI

/// The spacing scale: a 4 pt grid. Gaps and paddings come from here.
public enum Spacing {
    public static let xxs: CGFloat = 2
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    /// The screen's side margin: toolbar circles, text columns and capsules all start here.
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
    public static let xxxl: CGFloat = 32

    public static let all: [(name: String, value: CGFloat)] = [
        ("xxs", xxs), ("xs", xs), ("s", s), ("m", m), ("l", l), ("xl", xl), ("xxl", xxl), ("xxxl", xxxl),
    ]
}

/// Corner radii. Every rounded shape is continuous (`RoundedRectangle(cornerRadius:style: .continuous)`).
public enum Radius {
    /// Inline code, tiny chips.
    public static let xs: CGFloat = 4
    /// A team avatar at 36 pt.
    public static let avatar: CGFloat = 10
    /// A code-entry box.
    public static let codeBox: CGFloat = 12
    /// Inputs and selected rows.
    public static let input: CGFloat = 14
    /// Cards, bubbles, code cards.
    public static let card: CGFloat = 20
    /// The composer card.
    public static let composer: CGFloat = 24
    /// An inset grouped list's group.
    public static let group: CGFloat = 26

    public static let all: [(name: String, value: CGFloat)] = [
        ("xs", xs), ("avatar", avatar), ("codeBox", codeBox), ("input", input), ("card", card),
        ("composer", composer), ("group", group),
    ]
}

/// Fixed sizes of shared controls and rows.
public enum Sizing {
    /// A glass circle button, and the smallest touch target.
    public static let touch: CGFloat = 44
    /// The symbol inside a glass circle.
    public static let glassSymbol: CGFloat = 17
    /// A small circle inside the composer.
    public static let smallCircle: CGFloat = 36
    /// A full-width capsule button.
    public static let ctaLarge: CGFloat = 52
    /// An inline capsule button.
    public static let ctaInline: CGFloat = 40
    public static let ctaInlinePadding: CGFloat = 20
    /// A settings row.
    public static let settingsRow: CGFloat = 52
    /// A settings row's icon column.
    public static let settingsIcon: CGFloat = 22
    /// A two-line list row's minimum height.
    public static let listRow: CGFloat = 60
    /// A one-line list row's minimum height.
    public static let listRowCompact: CGFloat = 48
    /// A conversation avatar in a list.
    public static let avatar: CGFloat = 45
    /// A team avatar.
    public static let teamAvatar: CGFloat = 36
    /// A status dot.
    public static let statusDot: CGFloat = 8
    /// An unread dot in a list gutter.
    public static let unreadDot: CGFloat = 10
    /// A chip.
    public static let chip: CGFloat = 36
    /// A text input.
    public static let input: CGFloat = 52
    /// An empty state's column.
    public static let emptyStateWidth: CGFloat = 300
    /// A hairline.
    public static let hairline: CGFloat = 0.5
}

/// One text column per list: marks (dots, chevrons, icons, small avatars) hang in a leading
/// gutter, and every title, header and separator starts at `text`.
public struct ListColumn: Equatable, Sendable {
    /// The gutter's width.
    public var mark: CGFloat
    /// From the gutter to the text.
    public var gap: CGFloat

    public init(mark: CGFloat, gap: CGFloat) {
        self.mark = mark
        self.gap = gap
    }

    /// Where titles, headers, footers and separators start, from the row content's leading edge.
    public var text: CGFloat { mark + gap }

    /// Plain lists (Workspaces): a 32 pt gutter at the default text size.
    public static func plain(_ size: DynamicTypeSize) -> Self {
        Self(mark: scaled(32, size), gap: 0)
    }

    /// Grouped lists (Settings): a 22 pt icon column, growing to twice that, then 14 pt to the text.
    public static func grouped(_ size: DynamicTypeSize) -> Self {
        Self(mark: min(scaled(22, size), 44), gap: 14)
    }

    /// Conversation lists (Chiefs): a 26 pt gutter for the unread dot, then the avatar and 12 pt.
    public static func conversation(_ size: DynamicTypeSize) -> Self {
        Self(mark: 26 + Sizing.avatar, gap: 12)
    }

    /// `value` at the default size, scaled the way `.body` text scales.
    public static func scaled(_ value: CGFloat, _ size: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        return UIFontMetrics(forTextStyle: .body).scaledValue(for: value, compatibleWith: traits)
    }
}
