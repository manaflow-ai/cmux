import AppKit
@testable import CmuxNextHome
import Testing

/// Verifies ``HomeRecipientField`` caches Rust `compose.field.arrange` results across
/// `height(forWidth:)` and `layout()` passes at unchanged metrics and invalidates when width changes.
@MainActor @Suite struct HomeRecipientFieldArrangeCacheTests {
    @Test func cachesArrangeAcrossHeightAndLayoutPasses() throws {
        let field = HomeRecipientField(frame: NSRect(x: 0, y: 0, width: 420, height: 32))
        let h1 = field.height(forWidth: 420)
        let firstKey = try #require(field.cachedArrange?.key)
        #expect(firstKey.width == 420)

        // Immediate layout at identical width hits the cached arrangement and keeps subview frames stable.
        field.layout()
        #expect(field.cachedArrange?.key == firstKey)
        let firstFrames = field.subviews.map(\.frame)

        field.layout()
        #expect(field.cachedArrange?.key == firstKey)
        #expect(field.subviews.map(\.frame) == firstFrames)

        // Changing width invalidates the cache and updates the cached key.
        let h2 = field.height(forWidth: 300)
        #expect(field.cachedArrange?.key.width == 300)
        #expect(h1 >= HomeRecipientField.lineHeight)
        #expect(h2 >= HomeRecipientField.lineHeight)
    }
}
