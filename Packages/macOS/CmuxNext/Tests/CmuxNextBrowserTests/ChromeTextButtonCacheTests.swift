import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct ChromeTextButtonCacheTests {
    @Test func chromeTextButtonCachesTitleAndIntrinsicWidthAcrossHighlightAndUpdates() throws {
        let button = ChromeTextButton(title: "Reload", prominent: false, action: nil, target: nil)
        let firstKey = try #require(button.cachedTitleKey)
        #expect(firstKey.text == "Reload")
        let firstAttr = button.attributedTitle
        let firstSize = button.intrinsicContentSize
        #expect(button.cachedIntrinsicWidth?.width == firstSize.width)

        // Highlighting repaints fill without reallocating the attributed title or re-measuring width.
        button.isHighlighted = true
        button.isHighlighted = false
        #expect(button.attributedTitle === firstAttr)
        #expect(button.intrinsicContentSize == firstSize)

        // Same-title write is a no-op; a new title invalidates and updates.
        button.title = "Reload"
        #expect(button.attributedTitle === firstAttr)

        button.title = "Reload Page Now"
        #expect(button.cachedTitleKey?.text == "Reload Page Now")
        #expect(button.cachedIntrinsicWidth == nil)
        let updatedSize = button.intrinsicContentSize
        #expect(updatedSize.width > firstSize.width)
        #expect(button.cachedIntrinsicWidth?.width == updatedSize.width)
    }
}
