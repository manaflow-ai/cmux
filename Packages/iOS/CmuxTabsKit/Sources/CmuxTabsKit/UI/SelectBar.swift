#if canImport(UIKit)
import SwiftUI

/// Select Tabs' top row as one layout (`SelectBarLayout`): the leading group first, Done last,
/// and the title between them when the row has one (three subviews; two without a title). Each is
/// asked for the width it wants and given its span, so a part that does not fit truncates inside
/// its own span instead of drawing over its neighbour. The system mirrors the row for a
/// right-to-left language.
struct SelectBarRow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let wanted = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, subviews.count - 1))
        return CGSize(width: proposal.width ?? wanted, height: proposal.height ?? (sizes.map(\.height).max() ?? 0))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let leading = subviews.first, let trailing = subviews.last, subviews.count == 2 || subviews.count == 3 else { return }
        let title = subviews.count == 3 ? subviews[1] : nil
        let frames = SelectBarLayout(width: bounds.width, spacing: spacing).frames(
            leading: leading.sizeThatFits(.unspecified).width, title: title?.sizeThatFits(.unspecified).width ?? 0,
            trailing: trailing.sizeThatFits(.unspecified).width)
        for (subview, span) in [(leading, frames.leading), (title, frames.title), (trailing, frames.trailing)] {
            subview?.place(at: CGPoint(x: bounds.minX + span.minX, y: bounds.midY), anchor: .leading,
                           proposal: ProposedViewSize(width: span.width, height: bounds.height))
        }
    }
}

/// Select Tabs' mark: a filled circle with a check on a selected card, an empty ring on the
/// others. One mark, in one place on every card (where the close button is outside the mode).
///
/// It is drawn over a tab's own page, which may be black or white in either appearance, so
/// neither state leans on the page for contrast: the ring is white between two dark hairlines
/// over a faint dark disc, and the filled circle carries a ring of its glyph's colour (a white
/// rim round a dark fill, a dark one round a light fill).
struct SelectionCheck: View {
    var selected: Bool
    var size: CGFloat = SelectionCheck.side
    @Environment(\.tabsKitTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// On a card: a point wider on each side than the close button it stands in for.
    static let side: CGFloat = 24

    var body: some View {
        let fill = theme.colors.selectionFill ?? theme.colors.accent
        ZStack {
            Circle().fill(Color.black.opacity(0.2))
            Circle().strokeBorder(Color.white, lineWidth: 2)
            // The ring's inner edge, for a white page (its outer edge is the hairline below).
            Circle().strokeBorder(Color.black.opacity(0.28), lineWidth: 1).padding(2)
            Circle().fill(fill).opacity(selected ? 1 : 0)
            Circle().strokeBorder(theme.colors.selectionGlyph, lineWidth: 1.5).opacity(selected ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.5, weight: .bold))
                .foregroundStyle(theme.colors.selectionGlyph)
                .opacity(selected ? 1 : 0)
                // The check grows into place; under Reduce Motion it only fades.
                .scaleEffect(selected || reduceMotion ? 1 : 0.5)
        }
        .frame(width: size, height: size)
        .background { Circle().strokeBorder(Color.black.opacity(0.3), lineWidth: 1).padding(-1) }
        .animation(theme.motion.resolve(.spring(response: 0.24, dampingFraction: 0.72)), value: selected)
    }
}

/// Select Tabs on a card: the mark in the card's top trailing corner, and round a selected card
/// an outline in the mark's colour, 4 pt out from the card so it never covers the page's edge.
/// The outline is what tells selected from not at a glance down the grid; a tint over the page
/// would not show on a black page and would dull a light one.
struct SelectionMark: View {
    var selected: Bool
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat
    /// The mark's distance from the card's top and trailing edges (the close button's, less the
    /// point the mark is wider by on each side: the two are concentric).
    var inset: CGFloat = OverviewLayout.closeInset - 1
    @Environment(\.tabsKitTheme) private var theme

    static let outline: CGFloat = 3
    static let gap: CGFloat = 4

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: radius + Self.gap, style: .continuous)
                .strokeBorder(theme.colors.selectionFill ?? theme.colors.accent, lineWidth: Self.outline)
                .frame(width: width + 2 * Self.gap, height: height + 2 * Self.gap)
                .offset(x: Self.gap, y: -Self.gap)
                .opacity(selected ? 1 : 0)
                .animation(theme.motion.resolve(.easeOut(duration: 0.16)), value: selected)
            SelectionCheck(selected: selected)
                .padding(inset)
        }
        .frame(width: width, height: height, alignment: .topTrailing)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
