@testable import CmuxNextTabs
import Testing

@MainActor
struct ScreenEmojiIconCacheTests {
    @Test func repeatedEmojiLookupHitsCacheWithoutRerendering() {
        let icons = ScreenEmojiIcon(maxEntries: 4)
        let first = icons.icon("🚀")
        let second = icons.icon("🚀")

        #expect(first == second)
        #expect(icons.renderCount == 1)
        #expect(icons.cachedCount == 1)
    }

    @Test func fifoEvictionPreservesRecentEmojisInsteadOfWipingCache() {
        let icons = ScreenEmojiIcon(maxEntries: 3)
        let a = icons.icon("🔥")
        let b = icons.icon("⭐️")
        let c = icons.icon("🎯")
        #expect(icons.renderCount == 3)
        #expect(icons.cachedCount == 3)

        // Adding a 4th emoji evicts only "🔥"; "⭐️" and "🎯" remain cached.
        let d = icons.icon("🧪")
        #expect(icons.renderCount == 4)
        #expect(icons.cachedCount == 3)

        #expect(icons.icon("⭐️") == b)
        #expect(icons.icon("🎯") == c)
        #expect(icons.icon("🧪") == d)
        #expect(icons.renderCount == 4)

        // "🔥" was evicted and renders again.
        let a2 = icons.icon("🔥")
        #expect(a2 != .none)
        #expect(icons.renderCount == 5)
        #expect(icons.cachedCount == 3)
    }

    @Test func sustainedChurnCompactsCursorAndStaysBounded() {
        let icons = ScreenEmojiIcon(maxEntries: 4)
        let emojis = ["😀", "😎", "🚀", "🔥", "⭐️", "🎯", "🧪", "🛠", "📦", "🧭"]
        for round in 0..<10 {
            for emoji in emojis {
                _ = icons.icon("\(emoji)\(round)")
            }
        }
        #expect(icons.cachedCount == 4)
        #expect(icons.renderCount == 100)
    }
}
