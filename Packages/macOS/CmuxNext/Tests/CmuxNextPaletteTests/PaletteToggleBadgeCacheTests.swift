import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
struct PaletteToggleBadgeCacheTests {
    @Test func toggleBadgeCachesCheckImageAndTracksStyleIntrinsicSizes() throws {
        let badge = PaletteToggleBadgeView()
        badge.style = .stateWord
        let wordSize = badge.intrinsicContentSize
        #expect(wordSize.width > 0)
        #expect(badge.intrinsicContentSize == wordSize)

        badge.style = .wordPill
        let pillSize = badge.intrinsicContentSize
        #expect(pillSize.width > wordSize.width)

        badge.style = .none
        #expect(badge.intrinsicContentSize == .zero)

        let first = try #require(badge.checkImage(for: .systemBlue, side: 14))
        let second = try #require(badge.checkImage(for: .systemBlue, side: 14))
        #expect(first === second)

        let differentInk = try #require(badge.checkImage(for: .systemRed, side: 14))
        #expect(differentInk !== first)
    }
}
