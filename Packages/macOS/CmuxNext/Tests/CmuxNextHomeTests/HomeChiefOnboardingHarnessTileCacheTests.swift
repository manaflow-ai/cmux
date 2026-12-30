import AppKit
@testable import CmuxNextHome
import Testing

@MainActor @Suite struct HomeChiefOnboardingHarnessTileCacheTests {
    @Test func cachesPaintAndDetailMeasurementsAcrossRepeatedUpdates() {
        let tile = HomeChiefOnboardingHarnessTile(id: "claude", title: "Claude Code", detail: "Ready to run", tag: "Default")
        var paints = 0
        var detailMeasures = 0
        tile.onPaint = { paints += 1 }
        tile.onMeasureDetailHeight = { detailMeasures += 1 }

        tile.applyInk(.light, accent: .systemBlue)
        #expect(paints == 1)

        // Repeated identical applyInk, showSetup, and backing-property calls hit the paint cache.
        tile.applyInk(.light, accent: .systemBlue)
        tile.showSetup(nil, line: "Ready to run")
        tile.viewDidChangeBackingProperties()
        #expect(paints == 1)

        // Selection toggle invalidates the paint cache.
        tile.isOn = true
        #expect(paints == 2)

        tile.isOn = true
        #expect(paints == 2)

        // Switching light -> dark ink invalidates the paint cache.
        tile.applyInk(.dark, accent: .systemBlue)
        #expect(paints == 3)

        tile.applyInk(.dark, accent: .systemBlue)
        #expect(paints == 3)

        // height(for:) and layout() at the same width share the cached detail measurement.
        let h = tile.height(for: 320)
        #expect(detailMeasures == 1)
        tile.frame = NSRect(x: 0, y: 0, width: 320, height: h)
        tile.layout()
        tile.layout()
        #expect(detailMeasures == 1)

        // Changing width invalidates the detail measurement cache.
        _ = tile.height(for: 240)
        #expect(detailMeasures == 2)
    }
}
