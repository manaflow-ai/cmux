import AppKit
@testable import CmuxNextLayout
import QuartzCore
import Testing

@MainActor struct PaneExclusionMaskZeroShiftTests {
    @Test func exclusionMaskShapeLayerDisablesImplicitActions() throws {
        let overlay = PaneOverlayView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let target = CALayer()
        target.frame = overlay.bounds
        overlay.applyExclusionMask([CGRect(x: 0, y: 0, width: 40, height: 200)], on: target)
        let mask = try #require(target.mask as? CAShapeLayer)
        for key in ["bounds", "position", "frame", "path", "fillRule", "mask"] {
            #expect(mask.actions?[key] is NSNull, "PaneOverlayView exclusion mask must suppress implicit \(key) action")
        }
    }
}
