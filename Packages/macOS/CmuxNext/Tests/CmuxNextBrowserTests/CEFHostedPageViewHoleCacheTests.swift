import AppKit
@testable import CmuxNextBrowser
import QuartzCore
import Testing

@MainActor @Suite struct CEFHostedPageViewHoleCacheTests {
    @Test func hostedPageViewCachesHoleMaskKeyAndReusesEmptyMask() throws {
        let view = CEFHostedPageView(frame: NSRect(x: 0, y: 0, width: 600, height: 400),
                                     makeLayerHost: { _ in nil },
                                     remoteRoot: { _ in nil })

        view.hole = .whole
        let wholeMask = try #require(view.layer?.mask)
        #expect(view.cachedHoleMaskKey == CEFHostedPageView.HoleMaskKey(hole: .whole, bounds: .zero))

        // Toggling to .none and back to .whole reuses the same empty mask layer.
        view.hole = .none
        #expect(view.layer?.mask == nil)
        view.hole = .whole
        #expect(view.layer?.mask === wholeMask)

        // Partial rect hole caches key with root bounds and updates only when size changes.
        let rectHole = CGRect(x: 0, y: 0, width: 200, height: 400)
        view.hole = .rect(rectHole)
        let shapeMask = try #require(view.layer?.mask as? CAShapeLayer)
        let rectKey1 = try #require(view.cachedHoleMaskKey)
        #expect(rectKey1.bounds.size == CGSize(width: 600, height: 400))

        // Repeat setFrameSize with identical size preserves cachedHoleMaskKey and mask.
        view.setFrameSize(NSSize(width: 600, height: 400))
        #expect(view.cachedHoleMaskKey == rectKey1)
        #expect(view.layer?.mask === shapeMask)

        // Resizing updates cachedHoleMaskKey to new bounds.
        view.setFrameSize(NSSize(width: 720, height: 400))
        #expect(view.cachedHoleMaskKey?.bounds.size == CGSize(width: 720, height: 400))
    }
}
