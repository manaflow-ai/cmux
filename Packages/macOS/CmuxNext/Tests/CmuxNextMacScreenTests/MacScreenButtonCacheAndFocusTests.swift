import AppKit
import CmuxNextDesign
@testable import CmuxNextMacScreen
import Testing

/// Verifies ``MacScreenButton`` reuses its cached ``attributedTitle`` and ``intrinsicContentSize``
/// across hover/highlight transitions that do not change text geometry, and draws its focus ring mask cleanly.
@MainActor @Suite struct MacScreenButtonCacheAndFocusTests {
    @Test func reusesTitleAndIntrinsicSizeAcrossHighlightAndDrawsFocusRing() throws {
        let button = MacScreenButton("Connect", role: .primary, hint: .return) {}
        let firstSize = button.intrinsicContentSize
        let firstKey = try #require(button.cachedTitleKey)
        #expect(firstSize.width > 0 && firstSize.height > 0)

        button.isHighlighted = true
        #expect(button.cachedTitleKey == firstKey)
        #expect(button.intrinsicContentSize == firstSize)

        button.isHighlighted = false
        #expect(button.cachedTitleKey == firstKey)

        button.frame = NSRect(origin: .zero, size: firstSize)
        let rep = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        button.drawFocusRingMask()
        NSGraphicsContext.restoreGraphicsState()
        #expect(rep.pixelsWide > 0)
    }
}
