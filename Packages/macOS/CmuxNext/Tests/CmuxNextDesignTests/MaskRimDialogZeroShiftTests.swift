import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor struct MaskRimDialogZeroShiftTests {
    @Test func stripClipMaskAndHolesDisableImplicitActions() throws {
        let mask = StripClipMaskLayer()
        for key in ["bounds", "position", "frame", "backgroundColor", "sublayers"] {
            #expect(mask.actions?[key] is NSNull, "StripClipMaskLayer must suppress implicit \(key) action")
        }

        mask.place(CGRect(x: 0, y: 0, width: 200, height: 120),
                   cutouts: [CGRect(x: 20, y: 20, width: 40, height: 40)],
                   scale: 2)
        let holes = try #require(mask.sublayers?.first as? CAShapeLayer)
        for key in ["bounds", "position", "frame", "path", "contentsScale", "fillColor", "onOrderIn", "onOrderOut"] {
            #expect(holes.actions?[key] is NSNull, "StripClipMaskLayer holes must suppress implicit \(key) action")
        }
    }

    @Test func wallpaperRimAndStrokeDisableImplicitActions() throws {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        host.wantsLayer = true
        let rim = WallpaperRimLayer(host: host)
        for key in ["bounds", "position", "frame", "colors", "startPoint", "endPoint", "hidden", "mask"] {
            #expect(rim.actions?[key] is NSNull, "WallpaperRimLayer must suppress implicit \(key) action")
        }

        let stroke = try #require(rim.mask as? CAShapeLayer)
        for key in ["bounds", "position", "frame", "path", "lineWidth", "strokeColor"] {
            #expect(stroke.actions?[key] is NSNull, "WallpaperRimLayer stroke must suppress implicit \(key) action")
        }
    }

    @Test func dialogCardSurfaceShadowLayersDisableImplicitActions() throws {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        let surface = CmuxDialogCardSurface(content: content, activeLook: nil)
        for key in ["bounds", "position", "frame", "shadowPath", "shadowOpacity", "shadowRadius", "shadowOffset", "mask"] {
            #expect(surface.shadowLayer.actions?[key] is NSNull, "CmuxDialogCardSurface shadowLayer must suppress implicit \(key) action")
        }

        let cutout = try #require(surface.shadowLayer.mask as? CAShapeLayer)
        for key in ["bounds", "position", "frame", "path"] {
            #expect(cutout.actions?[key] is NSNull, "CmuxDialogCardSurface shadowCutout must suppress implicit \(key) action")
        }
    }
}
