import AppKit
import QuartzCore
import Testing
@testable import CmuxNextOnboarding

@MainActor
@Suite("VisitCoachmarkCardNSView bubbleLayer implicit actions")
struct VisitCoachmarkCardLayerActionsTests {
    @Test func bubbleLayerDisablesImplicitActions() {
        let card = VisitCoachmarkCardNSView(frame: NSRect(x: 0, y: 0, width: 460, height: 100), onQuickFill: {})
        for key in ["bounds", "position", "path", "shadowPath", "strokeColor", "lineWidth"] {
            #expect(card.bubbleLayer.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
            #expect(card.bubbleLayer.action(forKey: key) == nil, "expected nil resolved action for \(key)")
        }
    }
}
