import AppKit
@testable import CmuxNextBrowser
import QuartzCore
import Testing

@MainActor
@Suite struct CEFInTreePageViewFastPathTests {
    @Test func quietPageLayersPopulatesDefaultActionsAndPreservesCustomActions() throws {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        root.wantsLayer = true
        let child = CALayer()
        let customAction = CABasicAnimation(keyPath: "opacity")
        child.actions = ["opacity": customAction]
        let rootLayer = try #require(root.layer)
        rootLayer.actions = nil
        rootLayer.addSublayer(child)

        CEFInTreePageView.quietPageLayers(of: root)
        for key in CEFInTreePageView.quietActionKeys {
            #expect(rootLayer.actions?[key] is NSNull)
            #expect(child.actions?[key] != nil)
        }
        #expect((child.actions?["opacity"] as AnyObject?) === customAction)

        // Second call is a steady-state no-op that preserves existing actions.
        CEFInTreePageView.quietPageLayers(of: root)
        #expect((child.actions?["opacity"] as AnyObject?) === customAction)
    }

    @Test func applyHoleCachesBoundsAndHoleKeyAcrossUnchangedResizes() throws {
        let view = CEFInTreePageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let holeRect = CGRect(x: 20, y: 20, width: 100, height: 80)
        view.hole = .rect(holeRect)

        let maskLayer = try #require(view.layer?.mask as? CAShapeLayer)
        let firstPath = try #require(maskLayer.path)
        let firstKey = try #require(view.appliedHoleKey)
        #expect(firstKey == CEFInTreePageView.HoleKey(hole: .rect(holeRect), bounds: NSRect(x: 0, y: 0, width: 400, height: 300)))

        // Unchanged setFrameSize skips mask path rebuild.
        view.setFrameSize(NSSize(width: 400, height: 300))
        #expect((view.layer?.mask as? CAShapeLayer) === maskLayer)
        #expect(maskLayer.path === firstPath)

        // Changing size updates appliedHoleKey and rebuilds mask path.
        view.setFrameSize(NSSize(width: 500, height: 300))
        #expect(view.appliedHoleKey?.bounds.width == 500)
        #expect(maskLayer.path !== firstPath)

        // Clearing hole removes mask cleanly.
        view.hole = .none
        #expect(view.layer?.mask == nil)
    }
}
