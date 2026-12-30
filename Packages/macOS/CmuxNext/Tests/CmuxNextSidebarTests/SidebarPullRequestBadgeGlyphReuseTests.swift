import AppKit
@testable import CmuxNextSidebar
import Testing

/// Verifies that ``SidebarPullRequestBadgeView`` reuses its pull-request glyph image across repeated
/// ``configure(_:)`` updates at the same glyph size.
@MainActor @Suite struct SidebarPullRequestBadgeGlyphReuseTests {
    @Test func reusesGlyphImageAcrossRepeatedConfigureCalls() throws {
        let badge = SidebarPullRequestBadgeView(frame: NSRect(x: 0, y: 0, width: 48, height: 18))
        badge.configure(SidebarPullRequestBadge(count: 1, status: .passing))
        let first = try #require(badge.glyph.image)

        badge.configure(SidebarPullRequestBadge(count: 4, status: .failing))
        let second = try #require(badge.glyph.image)
        #expect(second === first)

        badge.configure(nil)
        badge.configure(SidebarPullRequestBadge(count: 2, status: .merged))
        let third = try #require(badge.glyph.image)
        #expect(third === first)
    }
}
