import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite struct RowBadgeViewCacheTests {
    @Test func cachesRingChipColorsConfigureAndDensityAwareLayout() {
        let view = RowBadgeView(frame: NSRect(x: 0, y: 0, width: 40, height: 24))
        var configureWrites = 0
        var colorWrites = 0
        var layoutPasses = 0
        view.onConfigureWrite = { configureWrites += 1 }
        view.onColorWrite = { colorWrites += 1 }
        view.onLayoutPass = { layoutPasses += 1 }

        let red = NSColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1).cgColor
        let blue = NSColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1).cgColor
        view.ringColor = red
        view.ringColor = red
        view.chipColor = blue
        view.chipColor = blue
        #expect(colorWrites == 2)

        view.configure([.error, .working], look: .stack)
        view.configure([.error, .working], look: .stack)
        #expect(configureWrites == 1)

        view.layout()
        view.layout()
        #expect(layoutPasses == 1)

        // Height change invalidates cached layout once.
        view.frame = NSRect(x: 0, y: 0, width: 40, height: 30)
        view.layout()
        view.layout()
        #expect(layoutPasses == 2)

        // Density change invalidates cached layout cleanly.
        DensityTokens.$scoped.withValue(DensityPreset.ultraCompact.tokens) {
            view.layout()
        }
        let afterCompact = layoutPasses
        DensityTokens.$scoped.withValue(DensityPreset.spacious.tokens) {
            view.layout()
        }
        #expect(layoutPasses > afterCompact)

        // Look change re-configures and invalidates layout.
        view.configure([.error, .working], look: .pair)
        #expect(configureWrites == 2)
        let beforePairLayout = layoutPasses
        view.layout()
        #expect(layoutPasses == beforePairLayout + 1)
    }
}
