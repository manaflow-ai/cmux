import CmuxNextActions
@testable import CmuxNextCloudUI
import Foundation
import Testing

/// cmuxterm-hq#40718: the Cloud team publisher checks every chat's ids on the main thread on each change. A repeat
/// check is a lookup, not a JSON round trip through the FFI, answers as Rust does, and the memo stays bounded.
@Suite struct CloudTeamIDCheckTests {
    @Test func answersAsRustDoesEveryTime() {
        var ids = CloudTeamIDCheck()
        for text in ["vm_abc123", "not a vm", "sess-1", ""] {
            for _ in 0..<2 {
                #expect(ids.isVM(text) == DeepLink.isCloudVM(text))
                #expect(ids.isSession(text) == DeepLink.isCloudSessionID(text))
            }
        }
    }

    @Test func staysBounded() {
        var ids = CloudTeamIDCheck(limit: 8)
        for n in 0..<100 { _ = ids.isSession("sess-\(n)") }
        #expect(ids.count <= 8)
    }

    @Test func repeatChecksAreLookups() {
        var ids = CloudTeamIDCheck()
        let sessions = (0..<50).map { "sess-\($0)" }
        let clock = ContinuousClock()
        let raw = clock.measure { for _ in 0..<20 { for id in sessions { _ = DeepLink.isCloudSessionID(id) } } }
        for id in sessions { _ = ids.isSession(id) }
        let kept = clock.measure { for _ in 0..<20 { for id in sessions { _ = ids.isSession(id) } } }
        print("CLOUD-TEAM-ID-CHECK-BENCH ids=50 runs=20 ffi=\(raw) kept=\(kept)")
        #expect(kept < raw)
    }
}
