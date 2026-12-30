import AppKit
@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct AgentPaneSessionInfoPanelCacheTests {
    @Test func cachesMaskPathAcrossSteadyLayoutsAndMatchesRoundedRectHitTest() throws {
        let store = AgentPaneSessionInfoStore()
        let panel = AgentPaneSessionInfoPanel(store: store)
        panel.frame = NSRect(x: 0, y: 0, width: 320, height: 500)
        let hole = AgentPaneSessionInfoOverlay(rect: CGRect(x: 40, y: 60, width: 160, height: 120), radius: 16)
        panel.holes = [hole]
        panel.layout()

        let first = try #require(panel.cachedMask)
        panel.layout()
        let second = try #require(panel.cachedMask)
        #expect(first.path === second.path)

        // Resizing panel invalidates and rebuilds mask path.
        panel.frame = NSRect(x: 0, y: 0, width: 360, height: 500)
        panel.layout()
        let resized = try #require(panel.cachedMask)
        #expect(resized.path !== first.path)

        // Clearing holes clears mask and cache.
        panel.holes = []
        #expect(panel.cachedMask == nil)
        #expect(panel.layer?.mask == nil)

        // Rounded-rect yields(at:) must match CGPath(roundedRect:).contains(point) across interior, corners, and outside.
        panel.holes = [hole]
        let reference = CGPath(roundedRect: hole.rect, cornerWidth: hole.radius, cornerHeight: hole.radius, transform: nil)
        let probes: [CGPoint] = [
            CGPoint(x: 120, y: 120), // center
            CGPoint(x: 41, y: 61),   // outside top-left rounded arc inside bbox
            CGPoint(x: 46, y: 66),   // inside top-left rounded arc
            CGPoint(x: 199, y: 179), // outside bottom-right rounded arc inside bbox
            CGPoint(x: 192, y: 172), // inside bottom-right rounded arc
            CGPoint(x: 20, y: 20),   // completely outside
        ]
        for pt in probes {
            #expect(panel.yields(at: pt) == reference.contains(pt))
        }
    }
}
