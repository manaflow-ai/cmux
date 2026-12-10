import SwiftUI
import Testing
@testable import CmuxMobileAgentChat
#if os(iOS)
import UIKit
#endif

/// The slash-command list's height bound (`SlashSuggestionsBound`), the layout that applies
/// it between the list and the composer card (`ComposerSuggestionsLayout`), and the bottom
/// stack's column that proposes the composer its room (`BottomStackColumn`).
@MainActor
@Suite struct SlashSuggestionsBoundTests {
    @Test func takesWhatTheRoomLeavesOverTheCard() {
        #expect(SlashSuggestionsBound(room: 500).maxHeight(card: 192, spacing: 8) == 300)
    }

    @Test func neverLessThanOneRow() {
        // Landscape with the keyboard up, or the largest text size on a small phone: the card
        // alone fills the room.
        #expect(SlashSuggestionsBound(room: 220).maxHeight(card: 192, spacing: 8) == SlashSuggestionsBound.minRowHeight)
        #expect(SlashSuggestionsBound(room: 100).maxHeight(card: 370, spacing: 8) == SlashSuggestionsBound.minRowHeight)
    }

    @Test func unknownRoomFallsBackToFiveAndAHalfRows() {
        #expect(SlashSuggestionsBound(room: nil).maxHeight(card: 192, spacing: 8) == SlashSuggestionsBound.minRowHeight * 5.5)
        #expect(SlashSuggestionsBound(room: nil).maxHeight(card: 0, spacing: 0) == SlashSuggestionsBound.fallbackHeight)
    }

    @Test func aProposalCarriesTheRoomInItsHeight() {
        #expect(SlashSuggestionsBound(proposal: ProposedViewSize(width: 375, height: 408)).room == 408)
        #expect(SlashSuggestionsBound(proposal: ProposedViewSize(width: 375, height: -3)).room == 0)
        #expect(SlashSuggestionsBound(proposal: ProposedViewSize(width: 375, height: nil)).room == nil)
        #expect(SlashSuggestionsBound(proposal: .infinity).room == nil)
    }

    #if os(iOS)
    /// A list of `rows` 44 pt rows (marked as the capped list, as the composer marks its
    /// slash commands) over a `card` pt card in the composer's layout, under `over` pt of
    /// other views in the bottom stack's column with `room` (as the chat's dock sets it),
    /// measured at a phone's width with no height limit (as the dock measures its stack).
    private func stack(rows: Int, card: CGFloat, over: CGFloat? = nil, room: CGFloat?, capped: Bool = true) -> CGFloat {
        let column = BottomStackColumn(room: room, spacing: 12) {
            if let over { Color.clear.frame(height: over) }
            ComposerSuggestionsLayout(spacing: 8) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0 ..< rows, id: \.self) { row in
                            Text("/command\(row)").frame(maxWidth: .infinity, minHeight: SlashSuggestionsBound.minRowHeight)
                        }
                    }
                }
                .layoutValue(key: CappedSuggestionList.self, value: capped)
                Color.clear.frame(height: card)
            }
            .layoutValue(key: TakesStackRoom.self, value: true)
        }
        let host = UIHostingController(rootView: column)
        return host.sizeThatFits(in: CGSize(width: 375, height: CGFloat.greatestFiniteMagnitude)).height
    }

    @Test func aShortListIsAsTallAsItsRows() {
        #expect(abs(stack(rows: 2, card: 100, room: 600) - (2 * SlashSuggestionsBound.minRowHeight + 8 + 100)) < 0.5)
    }

    @Test func aLongListStopsAtTheRoom() {
        #expect(abs(stack(rows: 20, card: 100, room: 408) - 408) < 0.5)
    }

    /// What the stack shows over the composer (an error, queued prompts) and the spacing
    /// come out of the composer's room: the stack as a whole fills the room.
    @Test func theComposerTakesTheRoomTheOthersLeave() {
        #expect(abs(stack(rows: 20, card: 100, over: 60, room: 408) - 408) < 0.5)
    }

    /// No room from the host (the workspace tab's accessory before its first layout): the
    /// list falls back to five and a half rows.
    @Test func noRoomFallsBack() {
        let height = stack(rows: 20, card: 100, over: 60, room: nil)
        #expect(abs(height - (60 + 12 + SlashSuggestionsBound.fallbackHeight + 8 + 100)) < 0.5, "the stack is \(height) pt")
    }

    /// The I35 and I52 hangs' shape: a card nearly as tall as the room (the 16e at AX5 with
    /// the keyboard up). The list keeps one row and the stack is taller than its room, its
    /// height fixed by sizes alone, wherever it is drawn.
    @Test func aCardThatFillsTheRoomLeavesOneRow() {
        let height = stack(rows: 20, card: 370, room: 395)
        #expect(abs(height - (SlashSuggestionsBound.minRowHeight + 8 + 370)) < 0.5, "the stack is \(height) pt")
        let under = stack(rows: 20, card: 370, over: 60, room: 395)
        #expect(abs(under - (60 + 12 + SlashSuggestionsBound.minRowHeight + 8 + 370)) < 0.5, "the stack is \(under) pt")
    }

    /// The @ mention list is not the capped list: it keeps its own height.
    @Test func anUnmarkedListKeepsItsHeight() {
        #expect(abs(stack(rows: 3, card: 100, room: 120, capped: false) - (3 * SlashSuggestionsBound.minRowHeight + 8 + 100)) < 0.5)
    }
    #endif
}
