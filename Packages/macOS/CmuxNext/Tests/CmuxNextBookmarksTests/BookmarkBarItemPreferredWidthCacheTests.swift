import AppKit
@testable import CmuxNextBookmarks
import Foundation
import Testing

/// ``BookmarkBarItemView/preferredWidth`` caches measured title width per body font so repeated
/// bookmark-bar layout passes avoid redundant CoreText measurements.
@MainActor @Suite struct BookmarkBarItemPreferredWidthCacheTests {
    @Test func cachesPreferredWidthAcrossRepeatedLayoutQueries() throws {
        let url = try #require(URL(string: "https://example.com"))
        let node = BookmarkNode.bookmark("Documentation", url: url, in: "bar")
        let item = BookmarkBarItemView(node: node, image: nil)
        var measurements = 0
        item.measureTitleWidth = { title, _ in
            measurements += 1
            return CGFloat(title.count * 7)
        }

        let first = item.preferredWidth
        let second = item.preferredWidth
        let third = item.preferredWidth
        #expect(first == second)
        #expect(second == third)
        #expect(measurements == 1)
    }

    @Test func emptyTitleSkipsMeasurement() {
        let node = BookmarkNode.folder("", in: "bar")
        let item = BookmarkBarItemView(node: node, image: nil)
        var measurements = 0
        item.measureTitleWidth = { _, _ in
            measurements += 1
            return 42
        }

        _ = item.preferredWidth
        _ = item.preferredWidth
        #expect(measurements == 0)
    }
}
