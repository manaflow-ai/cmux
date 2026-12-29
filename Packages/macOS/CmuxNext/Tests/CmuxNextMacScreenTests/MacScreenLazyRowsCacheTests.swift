import AppKit
@testable import CmuxNextMacScreen
import Testing

@MainActor
@Suite
struct MacScreenLazyRowsCacheTests {
    @Test func lazyRowsCacheIntrinsicHeightAndFillBandAcrossRepeatedLayouts() throws {
        let items = (0..<60).map { _ in
            MacScreenLazyRows.Item(kind: "host") {
                let row = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 58))
                row.heightAnchor.constraint(equalToConstant: 58).isActive = true
                return row
            }
        }
        let view = MacScreenLazyRows.content(items, eager: false, separator: nil, paint: { _ in }, resized: {})
        let lazyRows = try #require(view as? MacScreenLazyRows)
        lazyRows.frame = NSRect(x: 0, y: 0, width: 320, height: 400)

        let firstHeight = lazyRows.intrinsicContentSize.height
        let secondHeight = lazyRows.intrinsicContentSize.height
        #expect(firstHeight == secondHeight)
        #expect(lazyRows.totalHeightComputeCount == 1)

        lazyRows.layout()
        #expect(lazyRows.fillPassCount == 1)

        lazyRows.layout()
        lazyRows.layout()
        #expect(lazyRows.fillPassCount == 1)

        lazyRows.frame = NSRect(x: 0, y: 0, width: 420, height: 400)
        lazyRows.layout()
        #expect(lazyRows.fillPassCount == 2)
    }

    @Test func nonContiguousJumpScrollStillMaterializesMiddleRowsOnReturn() throws {
        let items = (0..<60).map { _ in
            MacScreenLazyRows.Item(kind: "host") {
                let row = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 58))
                row.heightAnchor.constraint(equalToConstant: 58).isActive = true
                return row
            }
        }
        let scroll = MacScreenLazyRows.scrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 320, height: 300)
        let view = MacScreenLazyRows.content(items, eager: false, separator: nil, paint: { _ in }, resized: {})
        let lazyRows = try #require(view as? MacScreenLazyRows)
        lazyRows.frame = NSRect(x: 0, y: 0, width: 320, height: lazyRows.intrinsicContentSize.height)
        scroll.documentView = lazyRows
        scroll.layoutSubtreeIfNeeded()

        lazyRows.layout()
        let topPasses = lazyRows.fillPassCount
        let topBuilt = lazyRows.subviews.count
        #expect(topPasses >= 1)
        #expect(topBuilt > 0)

        // Jump straight to the bottom (disjoint from the top band)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: lazyRows.frame.height - 300))
        scroll.reflectScrolledClipView(scroll.contentView)
        lazyRows.layout()
        let bottomPasses = lazyRows.fillPassCount
        let bottomBuilt = lazyRows.subviews.count
        #expect(bottomPasses > topPasses)
        #expect(bottomBuilt > topBuilt)

        // Return to the middle — must materialize middle rows instead of hitting stale union band
        scroll.contentView.scroll(to: NSPoint(x: 0, y: lazyRows.frame.height / 2))
        scroll.reflectScrolledClipView(scroll.contentView)
        lazyRows.layout()
        #expect(lazyRows.fillPassCount > bottomPasses)
        #expect(lazyRows.subviews.count > bottomBuilt)
    }
}
