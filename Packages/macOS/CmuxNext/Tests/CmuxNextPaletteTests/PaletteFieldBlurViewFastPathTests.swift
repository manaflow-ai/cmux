import AppKit
@testable import CmuxNextPalette
import Testing

@MainActor
struct PaletteFieldBlurViewFastPathTests {
    @Test func layoutSkipsUnchangedPassesAndOnlyRecomputesLocationsOnHeightChange() {
        let view = PaletteFieldBlurView(frame: NSRect(x: 0, y: 0, width: 420, height: 60))
        var layoutCount = 0
        var locationsCount = 0
        view.onApplyLayout = { layoutCount += 1 }
        view.onComputeLocations = { locationsCount += 1 }

        view.layout()
        #expect(layoutCount == 1)
        #expect(locationsCount == 1)

        // Steady-state layout skips transaction and stop allocation.
        view.layout()
        #expect(layoutCount == 1)
        #expect(locationsCount == 1)

        // Width-only resize updates frames without reallocating gradient stops.
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 60)
        view.layout()
        #expect(layoutCount == 2)
        #expect(locationsCount == 1)

        // Height change recomputes gradient locations.
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 80)
        view.layout()
        #expect(layoutCount == 3)
        #expect(locationsCount == 2)
    }
}
