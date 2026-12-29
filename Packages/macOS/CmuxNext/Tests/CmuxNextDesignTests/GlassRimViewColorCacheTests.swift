import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
struct GlassRimViewColorCacheTests {
    @Test func skipsRedundantGradientColorWritesAcrossFadeDepthResizes() {
        let lookA = FloatingGlassLook(
            veil: .init(white: 0.11, alpha: 0.35),
            rimTop: .init(white: 1, alpha: 0.24),
            rimBottom: .init(white: 1, alpha: 0.06)
        )
        let lookB = FloatingGlassLook(
            veil: .init(white: 0.92, alpha: 0.35),
            rimTop: .init(white: 0, alpha: 0.16),
            rimBottom: .init(white: 0, alpha: 0.04)
        )

        let view = GlassRimView(cornerRadius: 12, look: lookA)
        view.frame = NSRect(x: 0, y: 0, width: 240, height: 120)
        #expect(view.colorsApplyCount == 1)

        view.fadeDepth = 36
        #expect(view.colorsApplyCount == 2)

        // Changing fadeDepth between two non-nil values keeps the same transparent bottom rim color.
        view.fadeDepth = 48
        #expect(view.colorsApplyCount == 2)

        view.look = lookB
        #expect(view.colorsApplyCount == 3)

        view.layout()
        #expect(view.layoutApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)
    }
}
