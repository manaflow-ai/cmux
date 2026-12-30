import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteTopBarHandleCapsuleAndLayoutCacheTests {
    @Test func cachesCapsulePaintAndGlyphLayoutAcrossSteadyCalls() {
        let handle = RemoteTopBarHandle()
        var capsulePaints = 0
        var layoutPasses = 0
        handle.onPaintCapsule = { capsulePaints += 1 }
        handle.onLayoutPass = { layoutPasses += 1 }

        // Init already painted default capsule; repeating identical fill/edge or appearance is a no-op.
        let lightFill = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 0.9)
        let darkFill = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 0.9)
        handle.fill = lightFill
        #expect(capsulePaints == 1)
        handle.fill = lightFill
        handle.viewDidChangeEffectiveAppearance()
        #expect(capsulePaints == 1)

        handle.fill = darkFill
        #expect(capsulePaints == 2)
        handle.viewDidChangeEffectiveAppearance()
        #expect(capsulePaints == 2)

        handle.layout()
        handle.layout()
        #expect(layoutPasses == 1)

        handle.frame = NSRect(x: 0, y: 0, width: 52, height: 14)
        handle.layout()
        handle.layout()
        #expect(layoutPasses == 2)
    }
}
