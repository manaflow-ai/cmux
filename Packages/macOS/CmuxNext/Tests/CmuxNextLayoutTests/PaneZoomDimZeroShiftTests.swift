import AppKit
@testable import CmuxNextLayout
import QuartzCore
import Testing

@MainActor struct PaneZoomDimZeroShiftTests {
    @Test func zoomDimGeometryAndPartLayersDisableImplicitActions() throws {
        let view = PaneZoomDimView()
        let dim = try #require(view.layer?.sublayers?.first)
        for key in ["bounds", "position", "frame"] {
            #expect(dim.actions?[key] is NSNull, "PaneZoomDimView dim layer must suppress implicit \(key) action")
        }
        // Opacity remains available for explicit proportional fades.
        #expect(dim.actions?["opacity"] == nil)

        let parts = try #require(dim.sublayers)
        #expect(parts.count == 4)
        for part in parts {
            for key in ["bounds", "position", "frame", "backgroundColor"] {
                #expect(part.actions?[key] is NSNull, "PaneZoomDimView part layer must suppress implicit \(key) action")
            }
        }
    }
}
