import AppKit
@testable import CmuxNextHome
import Testing

/// Verifies ``HomeRecipientField`` caches Rust `compose.field.arrange` results across
/// `height(forWidth:)` and `layout()` passes at unchanged metrics and invalidates when width changes.
@MainActor @Suite struct HomeRecipientFieldArrangeCacheTests {
    @Test func cachesArrangeAcrossHeightAndLayoutPasses() {
        let field = HomeRecipientField(frame: NSRect(x: 0, y: 0, width: 420, height: 32))
        let h1 = field.height(forWidth: 420)
        #expect(field.arrangeRuleEvalCount == 1)

        // Immediate layout at identical width hits the arrange cache without another rule evaluation.
        field.layout()
        #expect(field.arrangeRuleEvalCount == 1)
        let firstFrames = field.subviews.map(\.frame)

        // Second layout at identical width stays a cache hit and keeps subview frames stable.
        field.layout()
        #expect(field.arrangeRuleEvalCount == 1)
        #expect(field.subviews.map(\.frame) == firstFrames)

        // Changing width invalidates the cache and re-evaluates arrange.
        let h2 = field.height(forWidth: 300)
        #expect(field.arrangeRuleEvalCount == 2)
        #expect(h1 >= HomeRecipientField.lineHeight)
        #expect(h2 >= HomeRecipientField.lineHeight)
    }
}
