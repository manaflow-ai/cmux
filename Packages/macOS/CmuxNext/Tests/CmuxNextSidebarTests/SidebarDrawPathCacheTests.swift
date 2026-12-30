import AppKit
@testable import CmuxNextSidebar
import Testing

/// Verifies that ``WorkspacePaneShapeView`` caches pane frames and rounded ``NSBezierPath`` geometry
/// across redraws and clears the cache when ``WorkspacePaneShapeView/shape`` becomes nil.
@MainActor @Suite struct SidebarDrawPathCacheTests {
    private static func render(_ view: NSView) throws {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
    }

    @Test func paneShapeViewReusesTilePathsAcrossRedrawsAndClearsOnNil() throws {
        let view = WorkspacePaneShapeView()
        view.frame = NSRect(x: 0, y: 0, width: 180, height: WorkspacePaneShapeView.height)
        view.shape = SidebarPaneShape.split(
            axis: .horizontal, ratio: 0.5,
            .pane(.init(kind: .harness, tab: TabID("t1"), focused: true)),
            .pane(.init(kind: .browser, tab: TabID("t2")))
        )

        try Self.render(view)
        let first = try #require(view.cachedTileGeometry)
        #expect(first.tiles.count == 2)

        try Self.render(view)
        let second = try #require(view.cachedTileGeometry)
        #expect(second.tiles[0].path === first.tiles[0].path)
        #expect(second.tiles[1].path === first.tiles[1].path)

        view.frame.size.width = 220
        try Self.render(view)
        let resized = try #require(view.cachedTileGeometry)
        #expect(resized.tiles[0].path !== first.tiles[0].path)

        view.shape = nil
        #expect(view.cachedTileGeometry == nil)
    }
}
