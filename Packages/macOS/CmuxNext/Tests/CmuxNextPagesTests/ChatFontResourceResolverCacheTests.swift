@testable import CmuxNextPages
import Foundation
import Testing

@MainActor
struct ChatFontResourceResolverCacheTests {
    @Test func fifoEvictionPreservesRecentFontsInsteadOfWipingCache() {
        let resolver = ChatFontResourceResolver(maxCacheEntries: 3)
        let d1 = Data([1, 2, 3])
        let d2 = Data([4, 5, 6])
        let d3 = Data([7, 8, 9])
        let d4 = Data([10, 11, 12])

        resolver.store(d1, for: "/chunks/Inter-1.woff2")
        resolver.store(d2, for: "/chunks/Inter-2.woff2")
        resolver.store(d3, for: "/chunks/Inter-3.woff2")
        #expect(resolver.cachedCount == 3)

        // Updating an existing font key preserves all 3 cached entries.
        let d1Updated = Data([99])
        resolver.store(d1Updated, for: "/chunks/Inter-1.woff2")
        #expect(resolver.cachedCount == 3)
        #expect(resolver.cachedData(for: "/chunks/Inter-1.woff2") == d1Updated)

        // Adding a 4th key evicts only the oldest entry ("Inter-1").
        resolver.store(d4, for: "/chunks/Inter-4.woff2")
        #expect(resolver.cachedCount == 3)
        #expect(resolver.cachedData(for: "/chunks/Inter-1.woff2") == nil)
        #expect(resolver.cachedData(for: "/chunks/Inter-2.woff2") == d2)
        #expect(resolver.cachedData(for: "/chunks/Inter-3.woff2") == d3)
        #expect(resolver.cachedData(for: "/chunks/Inter-4.woff2") == d4)
    }

    @Test func sustainedChurnCompactsTwoStackQueueAndStaysBounded() {
        let resolver = ChatFontResourceResolver(maxCacheEntries: 4)
        for i in 0..<80 {
            resolver.store(Data([UInt8(i)]), for: "/chunks/font-\(i).woff2")
        }
        #expect(resolver.cachedCount == 4)
        #expect(resolver.cachedData(for: "/chunks/font-0.woff2") == nil)
        #expect(resolver.cachedData(for: "/chunks/font-75.woff2") == nil)
        for i in 76..<80 {
            #expect(resolver.cachedData(for: "/chunks/font-\(i).woff2") == Data([UInt8(i)]))
        }
    }
}
