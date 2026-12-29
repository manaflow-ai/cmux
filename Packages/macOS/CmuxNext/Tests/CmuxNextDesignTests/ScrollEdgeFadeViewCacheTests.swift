import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct ScrollEdgeFadeViewCacheTests {
    @Test func cachesMaskGeometryAcrossRepeatedFadePassesAndInvalidatesOnGeometryChanges() {
        _ = NSApplication.shared
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        let doc = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        scrollView.documentView = doc
        let fade = ScrollEdgeFadeView(scrollView: scrollView)
        var geometryApplies = 0
        fade.onApplyMaskGeometry = { geometryApplies += 1 }

        // Init already populated mask geometry; repeat updateFade/layout hits cache.
        fade.updateFade(animated: false)
        fade.layout()
        #expect(geometryApplies == 0)

        // Resizing bounds invalidates mask geometry once; repeat hits cache.
        fade.frame = NSRect(x: 0, y: 0, width: 200, height: 180)
        fade.layout()
        #expect(geometryApplies == 1)
        fade.updateFade(animated: false)
        #expect(geometryApplies == 1)

        // Updating topClip, holdsTopEdge, and topCurve each invalidate once.
        fade.topClip = 24
        #expect(geometryApplies == 2)
        fade.updateFade(animated: false)
        #expect(geometryApplies == 2)

        fade.holdsTopEdge = true
        #expect(geometryApplies == 3)
        fade.updateFade(animated: false)
        #expect(geometryApplies == 3)

        fade.topCurve = [CGPoint(x: 0, y: 0), CGPoint(x: 20, y: 1)]
        #expect(geometryApplies == 4)
        fade.updateFade(animated: false)
        #expect(geometryApplies == 4)

        // External mask replacement forces reapply.
        fade.layer?.mask = nil
        fade.updateFade(animated: false)
        #expect(geometryApplies == 5)
    }
}
