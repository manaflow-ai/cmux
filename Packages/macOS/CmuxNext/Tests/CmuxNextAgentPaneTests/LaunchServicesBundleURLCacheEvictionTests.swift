import CmuxNextCompat
@testable import CmuxNextAgentPane
import Foundation
import Testing

@Suite struct LaunchServicesBundleURLCacheEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentBundleIDs() {
        let now = ContinuousClock.now
        let calls = Mutex(0)
        let cache = LaunchServicesBundleURLCache(
            ttl: .seconds(60),
            maxEntries: 2,
            now: { now },
            lookup: { id in
                calls.withLock { $0 += 1 }
                return URL(fileURLWithPath: "/Applications/\(id).app")
            }
        )

        _ = cache.url(for: "com.example.a")
        _ = cache.url(for: "com.example.b")
        #expect(cache.count == 2)
        #expect(calls.withLock { $0 } == 2)

        // Inserting a 3rd bundle ID evicts only the oldest ("com.example.a"), keeping "com.example.b" resident.
        _ = cache.url(for: "com.example.c")
        #expect(cache.count == 2)
        #expect(calls.withLock { $0 } == 3)

        _ = cache.url(for: "com.example.b")
        #expect(calls.withLock { $0 } == 3)

        _ = cache.url(for: "com.example.a")
        #expect(calls.withLock { $0 } == 4)
    }
}
