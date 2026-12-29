import AppKit
@testable import CmuxNextActions
import Testing

@MainActor @Suite("MenuProfileCardView plate path cache")
struct MenuProfileCardCacheTests {
    @Test("reuses rounded plate NSBezierPath for unchanged bounds and invalidates on resize")
    func cachesPlatePath() {
        let card = MenuProfileCardView(title: "Ada Lovelace", subtitle: "ada@example.com", image: nil)
        card.layoutSubtreeIfNeeded()
        let first = card.platePath()
        let second = card.platePath()
        #expect(second === first)

        card.frame = NSRect(x: 0, y: 0, width: 320, height: card.frame.height)
        card.layoutSubtreeIfNeeded()
        let resized = card.platePath()
        #expect(resized !== first)
    }
}
