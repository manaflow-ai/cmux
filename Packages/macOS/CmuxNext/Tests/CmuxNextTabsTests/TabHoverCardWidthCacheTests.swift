import AppKit
import Testing
@testable import CmuxNextTabs

@MainActor
@Suite struct TabHoverCardWidthCacheTests {
    @Test func widthCacheReusesPlaceAndStatusMeasurementsAndReactsToLiveMetrics() {
        var cache = TabHoverCardWidthCache()
        var calls = 0
        cache.measure = { text, font in
            calls += 1
            return TabHoverCardWidthCache.defaultMeasure(text, font: font)
        }
        let small = NSFont.systemFont(ofSize: 11)
        let large = NSFont.systemFont(ofSize: 14)
        let place = "github.com/manaflow-ai/cmux/pull/90646"

        let w1 = cache.placeWidth(for: place, font: small, textLeading: 12, restWidth: 200, padding: 12, maxWidth: 420)
        let w2 = cache.placeWidth(for: place, font: small, textLeading: 12, restWidth: 200, padding: 12, maxWidth: 420)
        let w3 = cache.placeWidth(for: place, font: small, textLeading: 28, restWidth: 200, padding: 12, maxWidth: 420)
        #expect(w1 == w2)
        #expect(w3 >= w1)
        #expect(calls == 1)

        // Font change invalidates place cache.
        _ = cache.placeWidth(for: place, font: large, textLeading: 12, restWidth: 200, padding: 12, maxWidth: 420)
        #expect(calls == 2)

        // Status width caches per (text, font) and invalidates on change.
        let s1 = cache.statusWidth(for: "Needs input · 40s · Opus", font: small)
        let s2 = cache.statusWidth(for: "Needs input · 40s · Opus", font: small)
        #expect(s1 == s2)
        #expect(calls == 3)

        _ = cache.statusWidth(for: "Needs input · 41s · Opus", font: small)
        #expect(calls == 4)
    }
}
