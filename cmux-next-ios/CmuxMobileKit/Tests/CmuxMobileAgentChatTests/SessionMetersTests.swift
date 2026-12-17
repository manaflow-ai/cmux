import Foundation
@testable import CmuxMobileAgentChat
import Testing

@Suite struct SessionMetersTests {
    @Test func usageMapsToFractionAndLabels() {
        let usage = ContextUsage(used: 48_000, size: 200_000)
        #expect(usage.percent == 24)
        #expect(usage.tokensLabel == "48K of 200K tokens")
        #expect(!usage.isNearlyFull)
        #expect(ContextUsage(used: 170_000, size: 200_000).isNearlyFull)
        #expect(ContextUsage(used: 5, size: 0).fraction == 0)
        #expect(ContextUsage(used: 300, size: 100).fraction == 1)
        #expect(ContextUsage.compact(1_500) == "1.5K")
        #expect(ContextUsage.compact(1_000_000) == "1M")
    }

    /// The meter's "48K of 200K tokens" was an English String: a German phone showed and heard it in
    /// English. It comes from the AgentChat catalog now.
    @Test func tokensLabelComesFromTheCatalog() throws {
        let path = try #require(ChatSpokenCounts.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        let format = german.localizedString(forKey: "mobile.agentChat.context.tokens", value: "-", table: nil)
        #expect(format == "%1$@ von %2$@ Tokens")
        #expect(String(format: format, "48K", "200K") == "48K von 200K Tokens")
    }
}
