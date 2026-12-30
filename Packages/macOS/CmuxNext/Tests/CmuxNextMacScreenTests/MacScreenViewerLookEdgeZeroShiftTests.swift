import AppKit
@testable import CmuxNextMacScreen
import CmuxNextTestSupport
import CmuxScreenKit
import QuartzCore
import Testing

@MainActor @Suite(.closesItsWindows) struct MacScreenViewerLookEdgeZeroShiftTests {
    @Test func lookAEdgeLayerDisablesImplicitActions() throws {
        let viewer = MacScreenHubViewer(deviceID: "0b6c1a2e-3d4f-4a5b-8c9d-aabbccddeeff") { nil }
        let pane = MacScreenPane(hubDevice: viewer, name: "Studio MacBook Pro", preferences: ScreenPreferences(), viewerLook: .a)
        defer { pane.close() }
        pane.view.frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        pane.view.layoutSubtreeIfNeeded()

        func findEdgeLayer(in view: NSView) -> CALayer? {
            if let sublayers = view.layer?.sublayers {
                for layer in sublayers where layer.actions?["borderColor"] is NSNull && layer.borderWidth > 0 {
                    return layer
                }
            }
            for child in view.subviews {
                if let found = findEdgeLayer(in: child) { return found }
            }
            return nil
        }

        let edge = try #require(findEdgeLayer(in: pane.view))
        for key in ["bounds", "position", "frame", "borderColor", "borderWidth", "cornerRadius", "hidden"] {
            #expect(edge.actions?[key] is NSNull, "MacScreenLookA edge layer must suppress implicit \(key) action")
        }
    }
}
