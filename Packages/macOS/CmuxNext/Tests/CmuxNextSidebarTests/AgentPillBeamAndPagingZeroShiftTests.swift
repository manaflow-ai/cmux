import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor struct AgentPillBeamAndPagingZeroShiftTests {
    @Test func agentPillCapsuleDisablesImplicitActions() throws {
        let view = SidebarAgentPillView(frame: NSRect(x: 0, y: 0, width: 64, height: 18))
        let capsule = try #require(view.layer?.sublayers?.first)
        for key in ["bounds", "position", "frame", "backgroundColor", "cornerRadius", "hidden"] {
            #expect(capsule.actions?[key] is NSNull, "SidebarAgentPillView capsule must suppress implicit \(key) action")
        }
    }

    @Test func agentBeamEdgeDisablesImplicitActions() throws {
        let view = SidebarAgentBeamView(frame: NSRect(x: 0, y: 0, width: 200, height: 28))
        let edge = try #require(view.layer?.sublayers?.first as? CAShapeLayer)
        for key in ["bounds", "position", "frame", "path", "strokeColor", "lineDashPattern", "lineWidth", "hidden"] {
            #expect(edge.actions?[key] is NSNull, "SidebarAgentBeamView edge must suppress implicit \(key) action")
        }
    }

    @Test func spacePagingClipMaskDisablesImplicitActions() throws {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 400))
        view.wantsLayer = true
        SidebarSpacePaging.clip(view, below: 48)
        let mask = try #require(view.layer?.mask)
        for key in ["bounds", "position", "frame", "backgroundColor"] {
            #expect(mask.actions?[key] is NSNull, "SidebarSpacePaging clip mask must suppress implicit \(key) action")
        }
    }
}
