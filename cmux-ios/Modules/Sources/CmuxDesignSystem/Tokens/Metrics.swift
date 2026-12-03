import SwiftUI

/// The spacing scale: a 4 pt grid, with one 2 pt half step. Gaps and paddings come from here.
public enum Spacing {
    public static let xxs: CGFloat = 2
    public static let xs: CGFloat = 4
    /// Half step: a title to the line under it, a name to its tag.
    public static let tight: CGFloat = 6
    public static let s: CGFloat = 8
    /// Half step: a field to the message under it, an icon to its title in a button.
    public static let snug: CGFloat = 10
    public static let m: CGFloat = 12
    /// Half step: an input's inner padding, an avatar to the text beside it in a card.
    public static let roomy: CGFloat = 14
    public static let l: CGFloat = 16
    /// The screen's side margin: toolbar circles, text columns and capsules all start here.
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
    public static let xxxl: CGFloat = 32

    /// The steps off the 4 pt grid: `xxs` and the three half steps between its neighbors.
    public static let halfSteps: Set<String> = ["xxs", "tight", "snug", "roomy"]

    public static let all: [(name: String, value: CGFloat)] = [
        ("xxs", xxs), ("xs", xs), ("tight", tight), ("s", s), ("snug", snug), ("m", m), ("roomy", roomy),
        ("l", l), ("xl", xl), ("xxl", xxl), ("xxxl", xxxl),
    ]
}

/// How much a control or row fades when it cannot be used. Only the whole control fades: its
/// colors stay.
public enum Dimming {
    /// A disabled control (a primary capsule with nothing to send, a resend still counting
    /// down), and content waiting on its own request (code boxes while the code is checked).
    public static let disabled: Double = 0.4
    /// A row whose removal is under way.
    public static let leaving: Double = 0.5

    public static let all: [(name: String, value: Double)] = [("disabled", disabled), ("leaving", leaving)]
}

/// Corner radii. Every rounded shape is continuous (`RoundedRectangle(cornerRadius:style: .continuous)`).
public enum Radius {
    /// Inline code, tiny chips.
    public static let xs: CGFloat = 4
    /// A Mac's name tag.
    public static let tag: CGFloat = 6
    /// The pressed wash behind a plain button.
    public static let press: CGFloat = 8
    /// A team avatar at 36 pt.
    public static let avatar: CGFloat = 10
    /// A code-entry box.
    public static let codeBox: CGFloat = 12
    /// Inputs and selected rows.
    public static let input: CGFloat = 14
    /// A selected row's background.
    public static let selectedRow: CGFloat = 14
    /// A one-line banner (half its 36 pt height).
    public static let banner: CGFloat = 18
    /// Cards, bubbles, code cards, a wrapped banner.
    public static let card: CGFloat = 20
    /// The composer card.
    public static let composer: CGFloat = 24
    /// An inset grouped list's group.
    public static let group: CGFloat = 26
    /// The page pushed aside by an open drawer.
    public static let sidebarCard: CGFloat = 44

    public static let all: [(name: String, value: CGFloat)] = [
        ("xs", xs), ("tag", tag), ("press", press), ("avatar", avatar), ("codeBox", codeBox), ("input", input),
        ("selectedRow", selectedRow), ("banner", banner), ("card", card), ("composer", composer),
        ("group", group), ("sidebarCard", sidebarCard),
    ]
}

/// Fixed sizes of shared controls and rows.
public enum Sizing {
    /// A glass circle button, and the smallest touch target.
    public static let touch: CGFloat = 44
    /// The symbol inside a glass circle.
    public static let glassSymbol: CGFloat = 17
    /// The floating action circle over a list (New Task), and its gap to the edges.
    public static let floatingAction: CGFloat = 56
    public static let floatingActionGap: CGFloat = 12
    /// A small circle inside the composer.
    public static let smallCircle: CGFloat = 36
    /// An icon action's symbol, in a 44 pt target.
    public static let iconAction: CGFloat = 16
    /// A full-width capsule button.
    public static let ctaLarge: CGFloat = 52
    /// A full-width capsule in a bar of choices (permission options).
    public static let ctaBar: CGFloat = 48
    /// An inline capsule button.
    public static let ctaInline: CGFloat = 40
    public static let ctaInlinePadding: CGFloat = 20
    /// A compact capsule's side padding.
    public static let ctaCompactPadding: CGFloat = 12
    /// The welcome's sign-in rows: their least height, and the gap between them.
    public static let ctaWelcome: CGFloat = 50
    public static let ctaWelcomeGap: CGFloat = 8
    /// A drawer's capsule button.
    public static let sidebarCapsule: CGFloat = 48
    /// A settings row.
    public static let settingsRow: CGFloat = 52
    /// A settings row's icon column.
    public static let settingsIcon: CGFloat = 22
    /// A settings row's symbol, and the most it grows to with the text.
    public static let settingsSymbol: CGFloat = 17
    public static let settingsSymbolMax: CGFloat = 34
    /// A row's disclosure chevron.
    public static let disclosureChevron: CGFloat = 13
    /// A two-line list row's minimum height.
    public static let listRow: CGFloat = 60
    /// A one-line list row's minimum height, and a drawer row's pitch.
    public static let listRowCompact: CGFloat = 48
    /// A team's row in the drawer.
    public static let teamRow: CGFloat = 60
    /// How far a selected row's background reaches past its content.
    public static let selectedRowInset: CGFloat = 10
    /// A conversation avatar in a list, and the most it grows to with the text.
    public static let avatar: CGFloat = 45
    public static let avatarMax: CGFloat = 64
    /// The account's avatar in Settings: in its row, and as the Account page's header.
    public static let accountAvatar: CGFloat = 40
    public static let accountHeaderAvatar: CGFloat = 64
    /// A team avatar, and the one in a settings row.
    public static let teamAvatar: CGFloat = 36
    public static let teamAvatarSmall: CGFloat = 28
    /// A status dot, and the most it grows to with the text.
    public static let statusDot: CGFloat = 8
    public static let statusDotMax: CGFloat = 16
    /// An unread dot in a list gutter.
    public static let unreadDot: CGFloat = 10
    /// A Mac's presence dot under a team's name: its size, the gap between dots, and how many show.
    public static let macDot: CGFloat = 7
    public static let macDotSpacing: CGFloat = 4
    public static let macDotLimit = 5
    /// A chip, and its side padding.
    public static let chip: CGFloat = 36
    public static let chipPadding: CGFloat = 14
    /// A banner or toast.
    public static let banner: CGFloat = 36
    /// A text input.
    public static let input: CGFloat = 52
    /// A code-entry box at the default text size, and the gap between boxes.
    public static let codeBox = CGSize(width: 48, height: 56)
    public static let codeBoxGap: CGFloat = 8
    /// The composer card's least height, and its side margin.
    public static let composerMinHeight: CGFloat = 96
    public static let composerSideMargin: CGFloat = 12
    /// An empty state's column, and its symbol.
    public static let emptyStateWidth: CGFloat = 300
    public static let emptyStateSymbol: CGFloat = 28
    /// A skeleton row's title and subtitle bars.
    public static let skeletonTitleBar: CGFloat = 14
    public static let skeletonSubtitleBar: CGFloat = 11
    /// A hairline, and the stroke of the page pushed aside by a drawer.
    public static let hairline: CGFloat = 0.5
    /// The `label` stroke around the selected one of a few choices (the code box being typed,
    /// the chosen appearance tile).
    public static let selectionStroke: CGFloat = 2
    /// An appearance tile's preview.
    public static let appearanceTile: CGFloat = 64
    /// The version line's distance under the last settings group.
    public static let versionFooterTop: CGFloat = 28
    /// How far the page behind a drawer slides.
    public static let sidebarParallax: CGFloat = 40
    /// The shadow of the page pushed aside by a drawer.
    public static let cardShadowRadius: CGFloat = 20
    public static let cardShadowOpacity: Float = 0.3
    public static let cardShadowOffset = CGSize(width: -4, height: 0)

    /// A drawer's width: three quarters of the screen, between 300 and 360 pt.
    public static func sidebarWidth(forScreenWidth width: CGFloat) -> CGFloat {
        min(360, max(300, (width * 0.75).rounded()))
    }

    public static let all: [(name: String, value: CGFloat)] = [
        ("touch", touch), ("glassSymbol", glassSymbol), ("floatingAction", floatingAction),
        ("floatingActionGap", floatingActionGap), ("smallCircle", smallCircle), ("iconAction", iconAction),
        ("ctaLarge", ctaLarge), ("ctaBar", ctaBar), ("ctaInline", ctaInline), ("ctaInlinePadding", ctaInlinePadding),
        ("ctaCompactPadding", ctaCompactPadding), ("ctaWelcome", ctaWelcome), ("ctaWelcomeGap", ctaWelcomeGap),
        ("sidebarCapsule", sidebarCapsule), ("settingsRow", settingsRow), ("settingsIcon", settingsIcon),
        ("settingsSymbol", settingsSymbol), ("settingsSymbolMax", settingsSymbolMax),
        ("disclosureChevron", disclosureChevron), ("listRow", listRow), ("listRowCompact", listRowCompact),
        ("teamRow", teamRow), ("selectedRowInset", selectedRowInset), ("avatar", avatar), ("avatarMax", avatarMax),
        ("accountAvatar", accountAvatar), ("accountHeaderAvatar", accountHeaderAvatar),
        ("teamAvatar", teamAvatar), ("teamAvatarSmall", teamAvatarSmall),
        ("statusDot", statusDot), ("statusDotMax", statusDotMax), ("unreadDot", unreadDot), ("macDot", macDot), ("macDotSpacing", macDotSpacing),
        ("chip", chip), ("chipPadding", chipPadding), ("banner", banner), ("input", input),
        ("codeBox.width", codeBox.width), ("codeBox.height", codeBox.height), ("codeBoxGap", codeBoxGap),
        ("composerMinHeight", composerMinHeight), ("composerSideMargin", composerSideMargin),
        ("emptyStateWidth", emptyStateWidth), ("emptyStateSymbol", emptyStateSymbol),
        ("skeletonTitleBar", skeletonTitleBar), ("skeletonSubtitleBar", skeletonSubtitleBar),
        ("hairline", hairline), ("selectionStroke", selectionStroke), ("appearanceTile", appearanceTile),
        ("versionFooterTop", versionFooterTop), ("sidebarParallax", sidebarParallax),
        ("cardShadowRadius", cardShadowRadius),
    ]
}

/// One text column per list: marks (dots, chevrons, icons, small avatars) hang in a leading
/// gutter, and every title, header and separator starts at `text`.
///
/// `text` is measured from the row content's leading edge: the screen edge in the plain lists
/// (their rows have no leading inset), the cell's content margin in the grouped lists (where the
/// system header and footer text start too).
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

    /// The plain lists' gutter at the default text size (Workspaces): dots and chevrons centered in it.
    public static let plainGutter: CGFloat = 32
    /// The grouped lists' icon column at the default text size (Settings), and its gap to the text.
    public static let groupedIcon: CGFloat = 22
    public static let groupedGap: CGFloat = 14
    /// The conversation lists' gutter for the unread dot, and the gap from the avatar to the text.
    public static let conversationGutter: CGFloat = 26
    public static let conversationGap: CGFloat = 12

    /// Plain lists (Workspaces): a 32 pt gutter at the default text size, the text right after it.
    public static func plain(_ size: DynamicTypeSize) -> Self {
        Self(mark: scaled(plainGutter, size), gap: 0)
    }

    /// Grouped lists (Settings): a 22 pt icon column, growing to twice that, then 14 pt to the text.
    public static func grouped(_ size: DynamicTypeSize) -> Self {
        Self(mark: min(scaled(groupedIcon, size), groupedIcon * 2), gap: groupedGap)
    }

    /// Conversation lists (Chiefs): a 26 pt gutter for the unread dot, then the avatar and 12 pt.
    public static func conversation(_ size: DynamicTypeSize) -> Self {
        Self(mark: conversationGutter + avatar(size), gap: conversationGap)
    }

    /// A conversation avatar's side: 45 pt at the default text size, growing with the text to 64 pt.
    public static func avatar(_ size: DynamicTypeSize) -> CGFloat {
        min(max(scaled(Sizing.avatar, size), Sizing.avatar), Sizing.avatarMax)
    }

    /// `value` at the default size, scaled the way `.body` text scales. Not `@ScaledMetric`: in
    /// list rows that scaled a 32 pt gutter to about 64 pt at the default size.
    public static func scaled(_ value: CGFloat, _ size: DynamicTypeSize) -> CGFloat {
        let category = UIContentSizeCategory(size)
        guard category != .large else { return value }
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        return UIFontMetrics(forTextStyle: .body).scaledValue(for: value, compatibleWith: traits)
    }
}

/// A plain list row's geometry (Workspaces), in one place: the real rows and the skeleton rows
/// standing in for them both read it, so a skeleton cannot drift from the rows it stands for.
public enum ListRowMetrics {
    /// A row's insets in its cell.
    public static let insets = EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 20)
    /// Between the title line and the status line.
    public static let lineSpacing: CGFloat = 3
    /// The text block's least height with its status line, and without.
    public static let minHeight: CGFloat = 40
    public static let compactMinHeight: CGFloat = 32
    /// The hairline ends this far from the trailing edge.
    public static let separatorTrailing: CGFloat = 16
    /// A section title's insets in its cell, above its first row.
    public static let headerInsets = EdgeInsets(top: 14, leading: 0, bottom: 2, trailing: 20)
}

/// Which list family a header, footer or label sits in.
public enum ListKind: Sendable, Equatable {
    /// Plain lists whose rows start at the screen edge (Workspaces).
    case plain
    /// Inset grouped lists with settings rows (an icon, then the title).
    case grouped
    /// Another column, fixed (a list with its own glyph size).
    case fixed(ListColumn)

    public func column(_ size: DynamicTypeSize) -> ListColumn {
        switch self {
        case .plain: .plain(size)
        case .grouped: .grouped(size)
        case let .fixed(column): column
        }
    }
}

extension View {
    /// Starts this plain-list header or footer, inline label or icon-less row at the list's text
    /// column (the rows' titles), not in the marks' gutter. Grouped (Settings) headers and footers
    /// do not take it: they keep the system position, as in iOS Settings.
    public func textColumn(_ kind: ListKind = .grouped) -> some View {
        modifier(TextColumnModifier(kind: kind))
    }
}

private struct TextColumnModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let kind: ListKind

    func body(content: Content) -> some View {
        content.padding(.leading, kind.column(dynamicTypeSize).text)
    }
}
