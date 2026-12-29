import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct SidebarNoticeCardBulletCacheTests {
    @Test func bulletedLinesReuseCachedParagraphStyleForSameFont() throws {
        let card = SidebarNoticeCardView()
        let first = card.bulleted("Faster tab switching")
        let cached = try #require(card.cachedBulletStyle)
        let firstStyle = try #require(first.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(firstStyle === cached.style)
        #expect(firstStyle.headIndent > 0)

        let second = card.bulleted("Lower memory usage")
        let secondStyle = try #require(second.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(secondStyle === firstStyle)
    }
}
