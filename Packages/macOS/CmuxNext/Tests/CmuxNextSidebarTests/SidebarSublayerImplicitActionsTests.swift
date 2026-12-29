import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor @Suite struct SidebarSublayerImplicitActionsTests {
    @Test func rowBadgeBackdropsDisableImplicitActions() {
        let view = RowBadgeView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        view.configure([.success], look: .stack)
        let layers = view.backdrops(at: 0)
        #expect(layers.count == 2)
        for layer in layers {
            for key in ["bounds", "position", "cornerRadius", "backgroundColor", "hidden", "zPosition"] {
                #expect(layer.actions?[key] is NSNull)
                #expect(layer.action(forKey: key) == nil)
            }
        }
    }

    @Test func presenceDotsDisableImplicitActions() {
        let view = PresenceDotsView(frame: NSRect(x: 0, y: 0, width: 60, height: 16))
        view.configure([SidebarPresence(id: "agent-1", name: "Agent", activity: .thinking)])
        #expect(view.dotLayers.count == 1)
        let dot = view.dotLayers[0]
        for key in ["bounds", "position", "cornerRadius", "backgroundColor", "hidden"] {
            #expect(dot.actions?[key] is NSNull)
            #expect(dot.action(forKey: key) == nil)
        }
    }

    @Test func sidebarResizeHandleLineDisablesImplicitActionsButPreservesOpacity() {
        let handle = SidebarResizeHandle(frame: NSRect(x: 0, y: 0, width: 10, height: 200))
        let line = handle.lineLayer
        for key in ["bounds", "position", "backgroundColor"] {
            #expect(line.actions?[key] is NSNull)
            #expect(line.action(forKey: key) == nil)
        }
        #expect(line.actions?["opacity"] == nil)
    }
}
