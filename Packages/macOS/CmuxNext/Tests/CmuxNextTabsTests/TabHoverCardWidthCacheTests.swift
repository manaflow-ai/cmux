import AppKit
import Testing
@testable import CmuxNextTabs

@MainActor
@Suite struct TabHoverCardWidthCacheTests {
    @Test func widthCacheStoresPlaceAndStatusEntriesAndReactsToLiveMetrics() {
        var cache = TabHoverCardWidthCache()
        let small = NSFont.systemFont(ofSize: 11)
        let large = NSFont.systemFont(ofSize: 14)
        let place = "github.com/manaflow-ai/cmux/pull/90646"

        #expect(cache.placeEntry == nil)
        let w1 = cache.placeWidth(for: place, font: small, textLeading: 12, restWidth: 200, padding: 12, maxWidth: 420)
        let w2 = cache.placeWidth(for: place, font: small, textLeading: 12, restWidth: 200, padding: 12, maxWidth: 420)
        let w3 = cache.placeWidth(for: place, font: small, textLeading: 28, restWidth: 200, padding: 12, maxWidth: 420)
        #expect(w1 == w2)
        #expect(w3 >= w1)
        #expect(cache.placeEntry?.text == place)
        #expect(cache.placeEntry?.font == small)
        #expect(cache.placeEntry?.width == TabHoverCardWidthCache.measure(place, font: small))

        let wLarge = cache.placeWidth(for: place, font: large, textLeading: 12, restWidth: 200, padding: 12, maxWidth: 420)
        #expect(wLarge >= w1)
        #expect(cache.placeEntry?.font == large)

        #expect(cache.statusEntry == nil)
        let status = "Needs input · 40s · Opus"
        let s1 = cache.statusWidth(for: status, font: small)
        let s2 = cache.statusWidth(for: status, font: small)
        #expect(s1 == s2)
        #expect(cache.statusEntry?.text == status)
        #expect(cache.statusEntry?.font == small)

        let nextStatus = "Needs input · 41s · Opus"
        let s3 = cache.statusWidth(for: nextStatus, font: small)
        #expect(s3 == TabHoverCardWidthCache.measure(nextStatus, font: small))
        #expect(cache.statusEntry?.text == nextStatus)
    }
}
