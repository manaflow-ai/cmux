import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor struct PopupOverlayPaneZeroShiftTests {
    @Test func popupHostShadowLayersDisableImplicitActions() throws {
        let host = PopupHostView(card: NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 80)))
        for key in ["bounds", "position", "frame", "opacity", "hidden", "shadowPath", "shadowOpacity", "shadowRadius", "shadowOffset", "mask"] {
            #expect(host.shadowLayer.actions?[key] is NSNull, "PopupHostView shadowLayer must suppress implicit \(key) action")
        }
        let cutout = try #require(host.shadowLayer.mask as? CAShapeLayer)
        for key in ["bounds", "position", "frame", "path"] {
            #expect(cutout.actions?[key] is NSNull, "PopupHostView shadowCutout must suppress implicit \(key) action")
        }
    }

    @Test func overlayClipMaskDisablesImplicitActions() throws {
        let clip = OverlayClipView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        clip.setVisibleRects([NSRect(x: 0, y: 0, width: 100, height: 120)], whole: false)
        let mask = try #require(clip.layer?.mask as? CAShapeLayer)
        for key in ["bounds", "position", "frame", "path", "fillRule"] {
            #expect(mask.actions?[key] is NSNull, "OverlayClipView mask must suppress implicit \(key) action")
        }
    }

    @Test func paneContentAreaCardClipMaskDisablesImplicitActions() throws {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let area = PaneContentAreaView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        root.addSubview(area)
        area.setChromeClip(card: CGRect(x: 0, y: 0, width: 300, height: 200), radius: 10, in: root)
        let mask = try #require(area.layer?.mask)
        for key in ["bounds", "position", "frame", "cornerRadius", "cornerCurve", "maskedCorners", "backgroundColor"] {
            #expect(mask.actions?[key] is NSNull, "PaneContentAreaView card clip mask must suppress implicit \(key) action")
        }
    }
}
