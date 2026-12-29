import AppKit
@testable import CmuxNextBookmarks
import Foundation
import Testing

@MainActor
@Suite
struct BookmarkBarItemLayoutCacheTests {
    @Test func layoutCachesMeasurementsAndSkipsIdenticalBounds() throws {
        let url = try #require(URL(string: "https://example.com/docs"))
        let node = BookmarkNode.bookmark("Documentation", url: url, in: "bar")
        let item = BookmarkBarItemView(node: node, image: nil)
        var labelHeightMeasures = 0
        item.measureLabelHeight = { _ in
            labelHeightMeasures += 1
            return 16
        }

        item.frame = NSRect(x: 0, y: 0, width: 120, height: 24)
        item.layout()
        #expect(item.layoutApplyCount == 1)
        #expect(labelHeightMeasures == 1)

        item.layout()
        item.layout()
        #expect(item.layoutApplyCount == 1)
        #expect(labelHeightMeasures == 1)

        item.frame = NSRect(x: 0, y: 0, width: 160, height: 24)
        item.layout()
        #expect(item.layoutApplyCount == 2)
        #expect(labelHeightMeasures == 1)
    }

    @Test func emptyTitleSkipsLabelHeightMeasurement() {
        let node = BookmarkNode.folder("", in: "bar")
        let item = BookmarkBarItemView(node: node, image: nil)
        var labelHeightMeasures = 0
        item.measureLabelHeight = { _ in
            labelHeightMeasures += 1
            return 16
        }

        item.frame = NSRect(x: 0, y: 0, width: 28, height: 24)
        item.layout()
        #expect(item.layoutApplyCount == 1)
        #expect(labelHeightMeasures == 0)
    }
}
