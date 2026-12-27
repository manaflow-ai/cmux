import AppKit
@testable import CmuxNextDesign
import QuartzCore
import Testing

@MainActor @Suite struct ShadowPathCacheTests {
    @Test func cachePopulatesReusesUpdatesAndClearsShadowPath() throws {
        var cache = ShadowPathCache()
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 120, height: 40)

        let built = cache.update(layer: layer, active: true, cornerRadius: 12)
        #expect(built)
        let first = try #require(layer.shadowPath)
        #expect(first.boundingBox == layer.bounds)

        // Repeated update with identical geometry must not churn CGPath.
        let rebuiltSame = cache.update(layer: layer, active: true, cornerRadius: 12)
        #expect(!rebuiltSame)
        #expect(layer.shadowPath === first)

        // Resize rebuilds shadowPath to the new bounds.
        layer.bounds = CGRect(x: 0, y: 0, width: 180, height: 50)
        let rebuiltResize = cache.update(layer: layer, active: true, cornerRadius: 12)
        #expect(rebuiltResize)
        let resized = try #require(layer.shadowPath)
        #expect(resized !== first)
        #expect(resized.boundingBox == layer.bounds)

        // Corner radius > half shorter side is safely clamped without crashing.
        let clamped = cache.update(layer: layer, active: true, cornerRadius: 999)
        #expect(clamped)
        #expect(layer.shadowPath?.boundingBox == layer.bounds)

        // Inactive clears shadowPath.
        let inactive = cache.update(layer: layer, active: false, cornerRadius: 12)
        #expect(!inactive)
        #expect(layer.shadowPath == nil)
    }

    @Test func overlaySurfaceMaintainsAndCachesShadowPathAcrossLayoutAndResize() throws {
        let surface = OverlaySurfaceView(material: .opaque, cornerRadius: 10)
        surface.castShadow = PopupStyle.elevation2
        surface.frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        surface.layoutSubtreeIfNeeded()

        let first = try #require(surface.layer?.shadowPath)
        #expect(first.boundingBox == surface.bounds)

        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        #expect(surface.layer?.shadowPath === first)

        surface.frame = NSRect(x: 0, y: 0, width: 260, height: 100)
        surface.layoutSubtreeIfNeeded()
        let resized = try #require(surface.layer?.shadowPath)
        #expect(resized !== first)
        #expect(resized.boundingBox == surface.bounds)

        surface.castShadow = nil
        #expect(surface.layer?.shadowPath == nil)
    }

    @Test func popupHostAndDialogCardCacheShadowPathAcrossUnchangedLayouts() throws {
        let card = NSView(frame: .zero)
        let host = PopupHostView(card: card)
        let margin = PopupStyle.standard.shadowMargin
        host.frame = NSRect(x: 0, y: 0, width: 200 + margin * 2, height: 100 + margin * 2)
        host.layoutSubtreeIfNeeded()

        let hostFirst = try #require(host.shadowLayer.shadowPath)
        #expect(hostFirst.boundingBox == host.restingCardRect)
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        #expect(host.shadowLayer.shadowPath === hostFirst)

        host.frame = NSRect(x: 0, y: 0, width: 260 + margin * 2, height: 120 + margin * 2)
        host.layoutSubtreeIfNeeded()
        let hostResized = try #require(host.shadowLayer.shadowPath)
        #expect(hostResized !== hostFirst)
        #expect(hostResized.boundingBox == host.restingCardRect)

        let dialog = CmuxDialogCardSurface(content: NSView(frame: .zero), activeLook: nil)
        dialog.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        dialog.layoutSubtreeIfNeeded()
        let dialogFirst = try #require(dialog.shadowLayer.shadowPath)
        #expect(dialogFirst.boundingBox == dialog.bounds)
        dialog.needsLayout = true
        dialog.layoutSubtreeIfNeeded()
        #expect(dialog.shadowLayer.shadowPath === dialogFirst)

        dialog.frame = NSRect(x: 0, y: 0, width: 360, height: 210)
        dialog.layoutSubtreeIfNeeded()
        let dialogResized = try #require(dialog.shadowLayer.shadowPath)
        #expect(dialogResized !== dialogFirst)
        #expect(dialogResized.boundingBox == dialog.bounds)
    }

    @Test func shortcutHintChipAndToastCacheShadowPathAcrossLayouts() throws {
        let chip = ShortcutHintChipView(reduceTransparency: .alwaysOpaque)
        chip.text = "⌘K"
        chip.frame = NSRect(x: 0, y: 0, width: 44, height: 20)
        chip.layoutSubtreeIfNeeded()

        let chipFirst = try #require(chip.layer?.shadowPath)
        #expect(chipFirst.boundingBox == chip.bounds)
        chip.needsLayout = true
        chip.layoutSubtreeIfNeeded()
        #expect(chip.layer?.shadowPath === chipFirst)

        chip.frame = NSRect(x: 0, y: 0, width: 60, height: 24)
        chip.layoutSubtreeIfNeeded()
        let chipResized = try #require(chip.layer?.shadowPath)
        #expect(chipResized !== chipFirst)
        #expect(chipResized.boundingBox == chip.bounds)

        let toast = CmuxToastView(toast: CmuxToast(id: "shadow-path-test", message: "Copied"), reduceTransparency: .alwaysOpaque)
        toast.frame = NSRect(x: 0, y: 0, width: 220, height: 48)
        toast.layoutSubtreeIfNeeded()
        let toastFirst = try #require(toast.layer?.shadowPath)
        #expect(toastFirst.boundingBox == toast.bounds)
        toast.needsLayout = true
        toast.layoutSubtreeIfNeeded()
        #expect(toast.layer?.shadowPath === toastFirst)

        toast.frame = NSRect(x: 0, y: 0, width: 280, height: 64)
        toast.layoutSubtreeIfNeeded()
        let toastResized = try #require(toast.layer?.shadowPath)
        #expect(toastResized !== toastFirst)
        #expect(toastResized.boundingBox == toast.bounds)
    }
}
