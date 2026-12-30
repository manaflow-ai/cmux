import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor struct AgentCursorCarrierZeroShiftTests {
    @Test func agentCursorLayerDisablesImplicitActions() {
        let carrier = AgentCursorCarrierView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        for key in ["bounds", "position", "frame", "sublayers", "hidden", "opacity"] {
            #expect(carrier.cursorLayer.actions?[key] is NSNull, "AgentCursorCarrierView cursorLayer must suppress implicit \(key) action")
        }
    }
}
