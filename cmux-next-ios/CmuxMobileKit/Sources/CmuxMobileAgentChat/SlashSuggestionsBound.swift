import SwiftUI

/// How tall the composer's slash-command list may be: what the composer's room leaves above
/// its card. The chat's dock lays its stack out at its ideal height and proposes none
/// (`ProposedWidthLayout`), so twenty commands once asked for 880 pt on any screen; the list
/// now takes this height and scrolls the rest, keeping every command.
///
/// The room comes down as a proposed height (`BottomStackColumn` proposes it to the composer,
/// `ComposerSuggestionsLayout` reads it), never from a frame read back. Twice it was read back
/// and hung the app on an iPhone 16e at the largest text size with "/" in the composer, where
/// the card and one row are taller than the room above the keyboard: first the list's own
/// bottom edge in the window (I35 audit, finding 1), then the composer's offset in the stack.
/// That offset is 0 in exact arithmetic, but the bottom-anchored stack's frame drifted it by a
/// few ulps on every pass; each drift re-sized the composer, which moved the stack, which
/// drifted the offset again, and the main thread re-laid the stack out forever (I52).
struct SlashSuggestionsBound: Equatable {
    /// A row's least height (a touch target); rows grow past it with Dynamic Type.
    static let minRowHeight: CGFloat = 44
    /// With no room given (a host that sets none, or before the dock's first layout):
    /// five rows and half of the sixth, so the list reads as scrollable.
    static let fallbackHeight: CGFloat = minRowHeight * 5.5

    /// The height the composer may take, list and card together; nil when the host does
    /// not say.
    var room: CGFloat?

    /// The room a proposal carries: its height when finite (nil and the infinite probe say
    /// nothing about the room above the keyboard).
    init(proposal: ProposedViewSize) {
        room = proposal.height.flatMap { $0.isFinite ? max(0, $0) : nil }
    }

    init(room: CGFloat?) {
        self.room = room
    }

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
/// takes its ideal height too, capped (`SlashSuggestionsBound`) by the proposed height when it
/// is marked `CappedSuggestionList` (a vertical `ScrollView`'s ideal height is its content's,
/// so the list is as tall as its rows while they fit, then scrolls). One pass over sizes:
/// nothing here reads a frame back, so no size it sets can change its own input.
struct ComposerSuggestionsLayout: Layout {
    var spacing: CGFloat = 8

    func measure(_ proposal: ProposedViewSize, subviews: Subviews) -> VerticalColumn {
        guard let card = subviews.last else { return VerticalColumn(spacing: spacing) }
        let bound = SlashSuggestionsBound(proposal: proposal)
        let ideal = ProposedViewSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil }, height: nil)
        let cardProposal = ProposedViewSize(width: ideal.width, height: bound.room)
        let cardHeight = card.sizeThatFits(cardProposal).height
        return VerticalColumn(spacing: spacing, proposals: subviews.map { subview in
            if subview == card { return cardProposal }
            guard subview[CappedSuggestionList.self] else { return ideal }
            let height = min(subview.sizeThatFits(ideal).height, bound.maxHeight(card: cardHeight, spacing: spacing))
            return ProposedViewSize(width: ideal.width, height: height)
        }, subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        measure(ProposedViewSize(width: bounds.width, height: proposal.height), subviews: subviews).place(subviews, in: bounds)
    }
}

/// Marks the bottom stack's subview that `BottomStackColumn` gives the room the others leave
/// (the composer).
struct TakesStackRoom: LayoutValueKey {
    static let defaultValue = false
}

/// The bottom stack's column (a `VStack` at its ideal height) that hands the composer its
/// room as a proposed height: the stack's room (`AgentChatSurface.stackRoom`, set from the
/// keyboard, the header and the dock alone) less the ideal heights of what the stack shows
/// over it (an error, the connection line, queued prompts) and the spacing between. Sizes
/// only, in one pass: where the stack is drawn never comes back into it, so it settles in
/// the pass that lays it out. When even the list's one-row floor does not fit, the column is
/// taller than its room and its top goes under the header; it still settles.
struct BottomStackColumn: Layout {
    var room: CGFloat?
    var spacing: CGFloat = 12

    func measure(width: CGFloat?, subviews: Subviews) -> VerticalColumn {
        let ideal = ProposedViewSize(width: width.flatMap { $0.isFinite ? $0 : nil }, height: nil)
        let others = subviews.filter { !$0[TakesStackRoom.self] }.map { $0.sizeThatFits(ideal).height }.reduce(0, +)
        let left = room.map { max(0, $0 - others - spacing * CGFloat(max(0, subviews.count - 1))) }
        return VerticalColumn(spacing: spacing, proposals: subviews.map {
            $0[TakesStackRoom.self] ? ProposedViewSize(width: ideal.width, height: left) : ideal
        }, subviews: subviews)
    }

    /// Its ideal height whatever height it is offered, as a `VStack` under `.fixedSize`.
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        measure(width: bounds.width, subviews: subviews).place(subviews, in: bounds)
    }
}

/// Inside the card, give the editor the height left after buttons and files.
/// Reuse the dock's one-way proposal so a compact keyboard layout can never
/// change its own input by growing the draft.
struct ComposerCardColumn: Layout {
    private func measure(_ proposal: ProposedViewSize, _ subviews: Subviews) -> VerticalColumn {
        let column = BottomStackColumn(room: SlashSuggestionsBound(proposal: proposal).room, spacing: 0)
        return column.measure(width: proposal.width, subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(proposal, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        measure(ProposedViewSize(width: bounds.width, height: proposal.height), subviews).place(subviews, in: bounds)
    }
}

/// A `VStack`'s geometry for the layouts above: subviews top to bottom, `spacing` apart,
/// each centered across the column. Each is placed with the proposal it was measured with, so
/// it is drawn at the size the column counted.
struct VerticalColumn {
    var spacing: CGFloat
    var proposals: [ProposedViewSize] = []
    var sizes: [CGSize] = []

    init(spacing: CGFloat) {
        self.spacing = spacing
    }

    init(spacing: CGFloat, proposals: [ProposedViewSize], subviews: LayoutSubviews) {
        self.spacing = spacing
        self.proposals = proposals
        sizes = zip(subviews, proposals).map { $0.sizeThatFits($1) }
    }

    /// As wide as its widest subview and as tall as all of them with the spacing between.
    var size: CGSize {
        CGSize(width: sizes.map(\.width).max() ?? 0,
               height: sizes.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, sizes.count - 1)))
    }

    func place(_ subviews: LayoutSubviews, in bounds: CGRect) {
        var y = bounds.minY
        for (subview, (proposal, size)) in zip(subviews, zip(proposals, sizes)) {
            subview.place(at: CGPoint(x: bounds.midX, y: y), anchor: .top, proposal: proposal)
            y += size.height + spacing
        }
    }
}
