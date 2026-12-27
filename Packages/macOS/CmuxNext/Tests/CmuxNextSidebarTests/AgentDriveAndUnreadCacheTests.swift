import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct AgentDriveAndUnreadCacheTests {
    @Test func agentDriveIndicatorCachesRenderedGlyphContents() throws {
        let view = AgentDriveIndicatorView(frame: .zero)
        let first = try #require(view.cachedSymbol(.browser, color: .systemBlue, scale: 2))
        let second = try #require(view.cachedSymbol(.browser, color: .systemBlue, scale: 2))
        #expect((first as AnyObject) === (second as AnyObject))

        let differentScale = try #require(view.cachedSymbol(.browser, color: .systemBlue, scale: 1))
        #expect((differentScale as AnyObject) !== (first as AnyObject))
    }

    @Test func unreadBadgeConfigureUpdatesStateAndHandlesRepeatNoOp() {
        let badge = UnreadBadgeView(frame: .zero)
        badge.configure(.count(3))
        #expect(badge.state == .count(3))
        #expect(!badge.isHidden)

        // Repeat configure with identical state preserves view state cleanly.
        badge.configure(.count(3))
        #expect(badge.state == .count(3))
        #expect(!badge.isHidden)

        badge.configure(.none)
        #expect(badge.state == .none)
        #expect(badge.isHidden)
    }
}
