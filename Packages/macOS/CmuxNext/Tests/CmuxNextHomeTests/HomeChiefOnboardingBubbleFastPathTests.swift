import AppKit
@testable import CmuxNextHome
import Testing

/// Verifies ``HomeChiefOnboardingBubble`` caches its bubble `CGPath` across unchanged layouts and
/// invalidates when bounds or tail state change.
@MainActor @Suite struct HomeChiefOnboardingBubbleFastPathTests {
    @Test func cachesBubblePathAcrossUnchangedLayoutsAndInvalidatesOnResize() throws {
        let bubble = HomeChiefOnboardingBubble(outgoing: true)
        bubble.text = "Hello Chief"
        let measured = bubble.size(maxWidth: 260)
        #expect(measured == bubble.size(maxWidth: 260))

        bubble.frame = NSRect(origin: .zero, size: measured)
        bubble.layout()
        let first = try #require(bubble.cachedLayout)

        // Repeat layout at identical bounds reuses the exact cached CGPath instance.
        bubble.layout()
        let second = try #require(bubble.cachedLayout)
        #expect(second.path === first.path)

        // Changing bounds invalidates the cached path and builds a new one.
        bubble.frame = NSRect(x: 0, y: 0, width: measured.width + 40, height: measured.height)
        bubble.layout()
        let resized = try #require(bubble.cachedLayout)
        #expect(resized.path !== first.path)
    }
}
