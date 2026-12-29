import AppKit
@testable import CmuxNextOnboarding
import QuartzCore
import Testing

@MainActor @Suite struct VisitCoachmarkBubbleActionsTests {
    @Test func bubbleLayerSuppressesImplicitLayerActions() {
        let card = VisitCoachmarkCardNSView(frame: NSRect(x: 0, y: 0, width: 460, height: 100), onQuickFill: {})
        card.layoutSubtreeIfNeeded()
        card.setNudged(true)
        for key in ["bounds", "position", "path", "fillColor", "strokeColor", "lineWidth", "shadowPath"] {
            #expect(card.bubbleLayer.actions?[key] is NSNull, "expected NSNull action entry for \(key)")
            #expect(card.bubbleLayer.action(forKey: key) == nil, "expected nil resolved action for \(key)")
        }
    }
}
