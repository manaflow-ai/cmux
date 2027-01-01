import AppKit
@testable import CmuxNextOnboarding
import QuartzCore
import Testing

@MainActor struct NativeClickCursorOverlayZeroShiftTests {
    @Test func overlayLayersDisableImplicitActions() throws {
        let overlay = NativeClickCursorOverlay()
        let children = try #require(overlay.rootLayer.sublayers)
        #expect(children.count == 3)

        let expectedKeys = ["bounds", "position", "frame", "hidden", "opacity", "backgroundColor", "transform", "path", "contents"]
        for layer in [overlay.rootLayer] + children {
            for key in expectedKeys {
                #expect(layer.actions?[key] is NSNull, "NativeClickCursorOverlay layer must suppress implicit \(key) action")
            }
        }
    }
}
