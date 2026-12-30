import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor struct SidebarIconSwatchZeroShiftTests {
    @Test func swatchLayerDisablesImplicitActions() throws {
        let iconView = SidebarIconView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        let swatch = try #require(iconView.layer?.sublayers?.first)
        for key in ["bounds", "position", "frame", "backgroundColor", "cornerRadius", "cornerCurve", "hidden"] {
            #expect(swatch.actions?[key] is NSNull, "SidebarIconView swatch must suppress implicit \(key) action")
        }
    }
}
