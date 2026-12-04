import SwiftUI

/// How tall the composer's slash-command list may be: what the composer's room (the height
/// the dock gives the bottom stack, less what the stack shows over the composer) leaves
/// above the composer's card. The chat's dock lays its stack out at its ideal height and
/// proposes none (`ProposedWidthLayout`), so twenty commands once asked for 880 pt on any
/// screen; the list now takes this height and scrolls the rest, keeping every command.
///
/// Only sizes go in, never where the list or the stack is drawn. The list's cap was its own
/// bottom edge (window y) less a ceiling; on an iPhone 16e at the largest text size the
/// card and one row are taller than the room above the keyboard, so the stack overflowed
/// its host, and where it was drawn moved with its height: the cap moved the list, the
/// list moved the cap, and the main thread re-laid the stack out forever when "/" was
/// typed (I35 audit, finding 1).
struct SlashSuggestionsBound: Equatable {
    /// A row's least height (a touch target); rows grow past it with Dynamic Type.
    static let minRowHeight: CGFloat = 44
    /// With no room given (a host that sets none, or before the dock's first layout):
    /// five rows and half of the sixth, so the list reads as scrollable.
    static let fallbackHeight: CGFloat = minRowHeight * 5.5

    /// The height the composer may take, list and card together; nil when the host does
    /// not say.
    var room: CGFloat?

    /// The list's cap over a card `card` tall, `spacing` under the list. Never less than
    /// one row, so the list still shows a command (and scrolls) when the room above the
    /// keyboard is smaller than that.
    func maxHeight(card: CGFloat, spacing: CGFloat) -> CGFloat {
        guard let room else { return Self.fallbackHeight }
        return max(Self.minRowHeight, room - card - spacing)
    }
}

/// Marks the composer's list that `ComposerSuggestionsLayout` caps (the slash commands' scroll
/// view). A marker on the view, not the composer's state, so a list fading out after the
/// text changed keeps its height.
struct CappedSuggestionList: LayoutValueKey {
    static let defaultValue = false
}

/// The composer: its suggestion list (slash commands or @ mentions) over its card. The card,
/// the last subview, takes its ideal height at the proposed width; each subview before it
/// takes its ideal height too, capped by `bound` when it is marked `CappedSuggestionList` (a
/// vertical `ScrollView`'s ideal height is its content's, so the list is as tall as its rows
/// while they fit, then scrolls). One pass over sizes: nothing here reads a frame back, so no
/// size it sets can change its own input.
struct ComposerSuggestionsLayout: Layout {
    var bound: SlashSuggestionsBound
    var spacing: CGFloat = 8

    /// Each subview's size, top to bottom, and the column's: as wide as its widest subview
    /// and as tall as all of them with the spacing between (a `VStack`'s size).
    struct Measured {
        var sizes: [CGSize]
        var size: CGSize
    }

    func measure(width: CGFloat?, subviews: Subviews) -> Measured {
        guard let card = subviews.last else { return Measured(sizes: [], size: .zero) }
        let proposal = ProposedViewSize(width: width, height: nil)
        let cardSize = card.sizeThatFits(proposal)
        var sizes: [CGSize] = []
        for list in subviews.dropLast() {
            var ideal = list.sizeThatFits(proposal)
            if list[CappedSuggestionList.self] {
                ideal.height = min(ideal.height, bound.maxHeight(card: cardSize.height, spacing: spacing))
            }
            sizes.append(ideal)
        }
        sizes.append(cardSize)
        let height = sizes.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, sizes.count - 1))
        return Measured(sizes: sizes, size: CGSize(width: sizes.map(\.width).max() ?? 0, height: height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(width: proposal.width.flatMap { $0.isFinite ? $0 : nil }, subviews: subviews).size
    }

    /// Top to bottom, each centered across the column (a `VStack`'s default alignment).
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let measured = measure(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for (subview, size) in zip(subviews, measured.sizes) {
            subview.place(at: CGPoint(x: bounds.midX, y: y), anchor: .top,
                          proposal: ProposedViewSize(width: bounds.width, height: size.height))
            y += size.height + spacing
        }
    }
}
