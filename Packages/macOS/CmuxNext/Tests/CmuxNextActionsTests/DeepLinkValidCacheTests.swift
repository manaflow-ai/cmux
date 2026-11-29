@testable import CmuxNextActions
import Foundation
import Testing

/// cmuxterm-hq#40718: Cloud id checks run per chat on the main thread on every change. The answer is kept, so a
/// repeat check is a lookup, not a JSON round trip through the FFI, and it answers the same as the first.
@Suite struct DeepLinkValidCacheTests {
    @Test func aRepeatCheckAnswersTheSame() {
        #expect(DeepLink.isCloudVM("vm_abc123"))
        #expect(DeepLink.isCloudVM("vm_abc123"))
        #expect(!DeepLink.isCloudVM("not a vm"))
        #expect(!DeepLink.isCloudVM("not a vm"))
        #expect(DeepLink.isCloudSessionID("sess-1"))
        #expect(!DeepLink.isCloudSessionID(""))
    }

    @Test func repeatChecksAreLookups() {
        let ids = (0..<50).map { "sess-\($0)" }
        for id in ids { _ = DeepLink.isCloudSessionID(id) }
        let started = Date()
        for _ in 0..<200 { for id in ids { _ = DeepLink.isCloudSessionID(id) } }
        let elapsed = Date().timeIntervalSince(started) * 1_000
        print("DEEPLINK-VALID-CACHE-BENCH ids=50 runs=200 total_ms=\(String(format: "%.2f", elapsed))")
        #expect(elapsed < 200)
    }
}
