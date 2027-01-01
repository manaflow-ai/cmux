import AppKit
import CmuxNextBridge
import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

@MainActor @Suite(.closesItsWindows)
struct TabDragGhostShadowPathTests {
    /// The dragged tab's layer: the one that casts the shadow (`.resize` is every layer's default gravity).
    private static func tabLayer(of ghost: TabDragGhostPanel) -> CALayer? {
        func walk(_ layer: CALayer) -> CALayer? {
            if layer.shadowOpacity > 0 { return layer }
            for sub in layer.sublayers ?? [] { if let found = walk(sub) { return found } }
            return nil
        }
        return ghost.panel.contentView?.layer.flatMap(walk)
    }

    @Test func dragGhostTabLayerSetsAndUpdatesRoundedShadowPath() throws {
        let ghost = TabDragGhostPanel(tabImage: nil, tabSize: CGSize(width: 160, height: 28),
                                      grabOffset: CGPoint(x: 20, y: 14), aspect: 1.6, scale: 2, onGlass: false)
        defer { ghost.panel.closeAfterTest() }
        let tabLayer = try #require(Self.tabLayer(of: ghost))
        let initial = try #require(tabLayer.shadowPath)
        #expect(initial.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 160, height: 28))

        ghost.render(TabDragGhostMotion(rect: CGRect(x: 100, y: 100, width: 160, height: 28), cardness: 0))
        let afterMove = try #require(tabLayer.shadowPath)
        #expect(afterMove.boundingBoxOfPath == CGRect(origin: .zero, size: tabLayer.bounds.size))

        ghost.render(TabDragGhostMotion(rect: CGRect(x: 140, y: 120, width: 210, height: 32), cardness: 0))
        let afterResize = try #require(tabLayer.shadowPath)
        #expect(afterResize.boundingBoxOfPath == CGRect(origin: .zero, size: tabLayer.bounds.size))
    }
}
