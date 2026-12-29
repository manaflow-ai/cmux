import AppKit
import QuartzCore
import Testing
@testable import CmuxNextAgentPane

@MainActor
struct AgentPaneSessionInfoEdgeFadeZeroShiftTests {
    @Test func edgeFadeMaskDisablesImplicitActionsOnResizeAndScroll() throws {
        let store = AgentPaneSessionInfoStore()
        let content = AgentPaneSessionInfoContent(store: store)
        content.frame = NSRect(x: 0, y: 0, width: 280, height: 320)
        content.layoutSubtreeIfNeeded()

        let scroll = try #require(content.subviews.compactMap { $0 as? NSScrollView }.first)
        let mask = try #require(scroll.contentView.layer?.mask as? CAGradientLayer)
        let actions = try #require(mask.actions)

        for key in ["bounds", "position", "frame", "colors", "locations"] {
            #expect(actions[key] is NSNull, "Expected \(key) implicit CA action to be disabled on edgeFadeMask")
        }

        content.frame = NSRect(x: 0, y: 0, width: 340, height: 420)
        content.layoutSubtreeIfNeeded()
        #expect(mask.frame == scroll.contentView.bounds)
        #expect((mask.animationKeys() ?? []).isEmpty)
    }
}
