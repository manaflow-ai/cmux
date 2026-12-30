@testable import CmuxNextAgentPane
import Testing

struct AcpmuxBundledBuildCacheFifoTests {
    private static func key(_ index: Int) -> AcpmuxBundledBuildCache.FileKey {
        AcpmuxBundledBuildCache.FileKey(
            path: "/opt/cmux/acpmux-\(index)",
            device: 1,
            inode: UInt64(index + 1),
            size: 1024,
            mtimeSec: 1_700_000_000,
            mtimeNsec: index
        )
    }

    @Test func fifoEvictionDropsOldestEntryWithoutWipingRecentBuilds() {
        let cache = AcpmuxBundledBuildCache(maxEntries: 3)
        let k1 = Self.key(1)
        let k2 = Self.key(2)
        let k3 = Self.key(3)
        let k4 = Self.key(4)

        cache.store("build-1", for: k1)
        cache.store("build-2", for: k2)
        cache.store("build-3", for: k3)
        #expect(cache.cachedCount == 3)

        // Updating an existing key keeps all 3 entries intact without duplicating queue order.
        cache.store("build-1b", for: k1)
        #expect(cache.cachedCount == 3)
        #expect(cache.cachedValue(for: k1) == "build-1b")

        // Adding a 4th key evicts only k1.
        cache.store("build-4", for: k4)
        #expect(cache.cachedCount == 3)
        #expect(cache.cachedValue(for: k1) == nil)
        #expect(cache.cachedValue(for: k2) == "build-2")
        #expect(cache.cachedValue(for: k3) == "build-3")
        #expect(cache.cachedValue(for: k4) == "build-4")
    }

    @Test func sustainedChurnKeepsMostRecentEntriesAcrossTwoStackReversals() {
        let cache = AcpmuxBundledBuildCache(maxEntries: 4)
        for i in 0..<100 {
            cache.store("b-\(i)", for: Self.key(i))
        }
        #expect(cache.cachedCount == 4)
        #expect(cache.cachedValue(for: Self.key(0)) == nil)
        #expect(cache.cachedValue(for: Self.key(95)) == nil)
        for i in 96..<100 {
            #expect(cache.cachedValue(for: Self.key(i)) == "b-\(i)")
        }
    }
}
