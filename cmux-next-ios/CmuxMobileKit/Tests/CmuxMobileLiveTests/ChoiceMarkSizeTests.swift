#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileMarkdown
@testable import CmuxMobileFeed
import Foundation
import Testing
import UIKit

/// A question option's choice mark (its circle or square) was a fixed 20 pt: at the largest accessibility text
/// size it sat beside 53 pt body text, a dot by a wall of text (2026-12-17, the chat's and the Feed's cards). It
/// grows with the text now, up to 32 pt, and the Feed's option text gives up the width it takes.
@MainActor
@Suite struct ChoiceMarkSizeTests {
    @Test func theMarkGrowsWithTheTextToItsCap() {
        #expect(ChoiceMarkSize.points(bodyPointSize: 17) == 20)
        #expect(ChoiceMarkSize.points(bodyPointSize: 23) == 27)
        #expect(ChoiceMarkSize.points(bodyPointSize: 53) == 32)
        #expect(ChoiceMarkSize.points(bodyPointSize: 14) == 16)
    }

    /// The Feed's release question at the default size and at AX5: the mark grows and the label's width shrinks
    /// by as much, so the two never overlap.
    @Test func theFeedCardsMarkFollowsTheTextSize() throws {
        let item = try #require(FeedStore.mockItems(now: Date()).first { $0.id == "feed-q-release" })
        func options(_ category: UIContentSizeCategory) throws -> [FeedRowLayout.OptionRow] {
            let key = FeedRowKey(item: item, state: FeedRowState(), width: 393, textSize: category.rawValue)
            let layout = FeedRowLayout.make(key, styles: NativeTextStyles(category: category), scale: 3)
            guard case .question(let card, _) = layout.answer else { Issue.record("no question card"); return [] }
            return card.options
        }
        let regular = try #require(try options(.large).first)
        let largest = try #require(try options(.accessibilityExtraExtraExtraLarge).first)
        #expect(regular.symbolSize == 20)
        #expect(largest.symbolSize == 32)
        #expect(largest.symbolFrame.width > regular.symbolFrame.width)
        for row in [regular, largest] {
            #expect(row.labelFrame.maxX <= row.symbolFrame.minX, "the label runs under the mark")
        }
    }
}
#endif
