import SwiftUI
import Testing
@testable import CmuxMobileAgentChat
#if os(iOS)
import UIKit
#endif

/// The slash-command list's height bound (`SlashSuggestionsBound`) and the layout that
/// applies it between the list and the composer card (`ComposerSuggestionsLayout`).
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

    #if os(iOS)
    /// A list of `rows` 44 pt rows (marked as the capped list, as the composer marks its
    /// slash commands) over a `card` pt card in the composer's layout, measured at a phone's
    /// width with no height limit (as the chat's dock measures its stack).
    private func composerHeight(rows: Int, card: CGFloat, room: CGFloat?, capped: Bool = true) -> CGFloat {
        let composer = ComposerSuggestionsLayout(bound: SlashSuggestionsBound(room: room), spacing: 8) {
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
        let host = UIHostingController(rootView: composer)
        return host.sizeThatFits(in: CGSize(width: 375, height: CGFloat.greatestFiniteMagnitude)).height
    }

    @Test func aShortListIsAsTallAsItsRows() {
        #expect(abs(composerHeight(rows: 2, card: 100, room: 600) - (2 * SlashSuggestionsBound.minRowHeight + 8 + 100)) < 0.5)
    }

    @Test func aLongListStopsAtTheRoom() {
        #expect(abs(composerHeight(rows: 20, card: 100, room: 408) - 408) < 0.5)
    }

    /// The I35 hang's shape: a card nearly as tall as the room (the 16e at AX5 with the
    /// keyboard up). The list keeps one row and the composer's height is fixed by sizes
    /// alone, wherever it is drawn.
    @Test func aCardThatFillsTheRoomLeavesOneRow() {
        let height = composerHeight(rows: 20, card: 370, room: 395)
        #expect(abs(height - (SlashSuggestionsBound.minRowHeight + 8 + 370)) < 0.5, "the composer is \(height) pt")
    }

    /// The @ mention list is not the capped list: it keeps its own height.
    @Test func anUnmarkedListKeepsItsHeight() {
        #expect(abs(composerHeight(rows: 3, card: 100, room: 120, capped: false) - (3 * SlashSuggestionsBound.minRowHeight + 8 + 100)) < 0.5)
    }
    #endif
}
