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

    /// Rounding up into the next unit or decimal place: "10K", not "10.0K"; "1M", not "1000K"; "2M", not "2.0M".
    @Test func compactRoundsBeforePickingTheUnit() {
        #expect(ContextUsage.compact(9_940) == "9.9K")
        #expect(ContextUsage.compact(9_960) == "10K")
        #expect(ContextUsage.compact(999_400) == "999K")
        #expect(ContextUsage.compact(999_600) == "1M")
        #expect(ContextUsage.compact(1_960_000) == "2M")
        #expect(ContextUsage.compact(1_500_000) == "1.5M")
        #expect(ContextUsage.compact(999) == "999")
    }
}
