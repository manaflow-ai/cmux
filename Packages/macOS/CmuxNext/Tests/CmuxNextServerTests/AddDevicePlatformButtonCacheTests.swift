import AppKit
@testable import CmuxNextServer
import Testing

@MainActor @Suite struct AddDevicePlatformButtonCacheTests {
    @Test func platformButtonCachesTitleAndIntrinsicWidthAcrossHighlight() throws {
        let button = AddDevicePlatformButton(title: "macOS", selected: true, tag: 0, target: nil, action: #selector(NSObject.description))
        let firstKey = try #require(button.cachedTitleKey)
        #expect(firstKey.title == "macOS")
        let firstAttr = button.attributedTitle
        let firstSize = button.intrinsicContentSize
        #expect(button.cachedIntrinsicWidth?.width == firstSize.width)

        // Highlighting changes fill without reallocating the attributed title or invalidating cached width.
        button.isHighlighted = true
        button.isHighlighted = false
        #expect(button.attributedTitle === firstAttr)
        #expect(button.intrinsicContentSize == firstSize)

        // Updating plain title invalidates both caches.
        button.title = "Linux Server"
        #expect(button.cachedTitleKey == nil)
        #expect(button.cachedIntrinsicWidth == nil)
    }
}
