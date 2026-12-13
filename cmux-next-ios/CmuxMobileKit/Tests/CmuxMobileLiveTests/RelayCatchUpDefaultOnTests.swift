#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileLive

/// Leo, 2026-12-12: "it\x27s just a refreshed thing that doesnt even serve up the cache". The relay cache
/// serves a cold open with no setting touched; only an explicit off stops it.
@Suite struct RelayCatchUpDefaultOnTests {
    @Test func relayCacheServesUnlessTurnedOff() throws {
        let name = "RelayCatchUpDefaultOnTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(RelayCatchUp.enabled(defaults))
        defaults.set(false, forKey: RelayCatchUp.enabledKey)
        #expect(!RelayCatchUp.enabled(defaults))
        defaults.set(true, forKey: RelayCatchUp.enabledKey)
        #expect(RelayCatchUp.enabled(defaults))
    }
}
#endif
