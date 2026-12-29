import AppKit
@testable import CmuxNextUpdatedCard
import Testing

@MainActor @Suite struct UpdatedCardMetricsCacheTests {
    @Test func paragraphStyleAndBaselineCacheReturnIdenticalResults() {
        let card = UpdatedCardView()
        let s1 = card.cachedStyle(18, wraps: true)
        let s2 = card.cachedStyle(18, wraps: true)
        #expect(s1 === s2)
        #expect(s1.minimumLineHeight == 18)
        #expect(s1.lineBreakMode == .byWordWrapping)

        let nowrap = card.cachedStyle(18, wraps: false)
        #expect(nowrap !== s1)
        #expect(nowrap.lineBreakMode == .byClipping)

        let font = NSFont.systemFont(ofSize: 13, weight: .regular)
        let b1 = card.cachedBaselineInLine(font, line: 18)
        let b2 = card.cachedBaselineInLine(font, line: 18)
        #expect(b1 == b2)
        #expect(b1 > 0)
    }
}
