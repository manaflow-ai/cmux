import AppKit
@testable import CmuxNextBookmarks
import Foundation
import Testing

@MainActor
@Suite
struct BookmarksBarLayoutCacheTests {
    private final class StubSource: BookmarksBarSource {
        var barNodes: [BookmarkNode] = []
        var otherNodes: [BookmarkNode] = []
        var awaitedIconsLanded = false

        func bookmarkChildren(of parent: String) -> [BookmarkNode] {
            if parent == BookmarkRoot.bar.rawValue { return barNodes }
            if parent == BookmarkRoot.other.rawValue { return otherNodes }
            return []
        }

        func favicon(for node: BookmarkNode) -> NSImage? { nil }
        func open(_ node: BookmarkNode, disposition: BookmarkOpenDisposition) {}
        func openAll(in folder: String) {}
        func moveToBar(_ id: String, index: Int) {}
        func addToBar(url: URL, title: String, index: Int) {}
        func contextMenu(for node: BookmarkNode?) -> NSMenu? { nil }
    }

    @Test func layoutCachesUnchangedGeometryAndMeasurements() throws {
        let source = StubSource()
        source.otherNodes = [BookmarkNode.bookmark("Archive", url: try #require(URL(string: "https://example.com")), in: BookmarkRoot.other.rawValue)]
        let bar = BookmarksBarView(frame: NSRect(x: 0, y: 0, width: 420, height: BookmarksBarView.height))
        bar.source = source

        var otherMeasures = 0
        var emptyMeasures = 0
        bar.measureOtherButtonWidth = { _ in
            otherMeasures += 1
            return 90
        }
        bar.measureEmptyLabelHeight = { _ in
            emptyMeasures += 1
            return 14
        }

        bar.layout()
        #expect(bar.layoutApplyCount == 1)
        #expect(otherMeasures == 1)
        #expect(emptyMeasures == 1)

        bar.layout()
        bar.layout()
        #expect(bar.layoutApplyCount == 1)
        #expect(otherMeasures == 1)
        #expect(emptyMeasures == 1)

        bar.frame = NSRect(x: 0, y: 0, width: 520, height: BookmarksBarView.height)
        bar.layout()
        #expect(bar.layoutApplyCount == 2)
        #expect(otherMeasures == 1)
        #expect(emptyMeasures == 1)
    }
}
