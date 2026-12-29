import AppKit
@testable import CmuxNextBookmarks
import Foundation
import Testing

/// Verifies that ``BookmarkBarItemView`` caches title height across repeated layout passes and skips height
/// measurement for icon-only bookmarks.
@MainActor @Suite struct BookmarkBarItemHeightCacheTests {
    @Test func cachesTitleHeightAcrossRepeatedLayouts() throws {
        let url = try #require(URL(string: "https://example.com"))
        let item = BookmarkBarItemView(node: BookmarkNode.bookmark("Docs", url: url, in: "bar"), image: nil)
        item.frame = NSRect(x: 0, y: 0, width: 120, height: 24)

        item.layoutSubtreeIfNeeded()
        let first = try #require(item.cachedTitleHeight)
        #expect(first.height > 0)

        item.frame.size.width = 96
        item.needsLayout = true
        item.layoutSubtreeIfNeeded()
        #expect(item.cachedTitleHeight?.key == first.key)
        #expect(item.cachedTitleHeight?.height == first.height)
    }

    @Test func emptyTitleSkipsHeightMeasurementOnLayout() {
        let item = BookmarkBarItemView(node: BookmarkNode.folder("", in: "bar"), image: nil)
        item.frame = NSRect(x: 0, y: 0, width: 32, height: 24)
        item.layoutSubtreeIfNeeded()
        #expect(item.cachedTitleHeight == nil)
    }
}
