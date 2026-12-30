import CmuxNextPalette
import Foundation
import Testing

struct FrecencyStoreSinglePassTests {
    @Test func recordPickUpdatesScoresEnforcesPerPrefixCapAndKeepsIsLast() {
        var store = FrecencyStore()
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

        // Fill prefix "t" past picksPerPrefix (8) with 10 distinct rows.
        for i in 0..<10 {
            store.recordPick("row-\(i)", query: "tab", at: t0.addingTimeInterval(Double(i) * 10))
        }

        let tPicks = store.picks.filter { $0.prefix == "t" }
        #expect(tPicks.count == FrecencyStore.picksPerPrefix)
        // Oldest two rows (row-0, row-1) were evicted; newest row-9 is marked isLast.
        #expect(!tPicks.contains(where: { $0.key == "row-0" }))
        #expect(!tPicks.contains(where: { $0.key == "row-1" }))
        #expect(tPicks.filter(\.isLast).map(\.key) == ["row-9"])

        // Re-picking an existing row increments its decayed score and flips isLast.
        store.recordPick("row-5", query: "tab", at: t0.addingTimeInterval(200))
        let afterRepick = store.picks.filter { $0.prefix == "t" }
        #expect(afterRepick.count == FrecencyStore.picksPerPrefix)
        #expect(afterRepick.filter(\.isLast).map(\.key) == ["row-5"])
        let row5 = afterRepick.first { $0.key == "row-5" }
        #expect((row5?.score ?? 0) > 1.5)
    }

    @Test func forgetPromotesNewestRemainingPickPerAffectedPrefixAndUpdatesRowKeys() {
        var store = FrecencyStore()
        let t0 = Date(timeIntervalSinceReferenceDate: 2_000_000)

        store.record("alpha", at: t0)
        store.recordPick("alpha", query: "al", at: t0)
        store.recordPick("beta", query: "al", at: t0.addingTimeInterval(10))
        store.recordPick("gamma", query: "al", at: t0.addingTimeInterval(20))

        #expect(store.rowKeys == Set(["alpha", "beta", "gamma"]))

        // Forgetting "gamma" (the current isLast for "a" and "al") promotes "beta".
        store.forget("gamma")
        #expect(store.rowKeys == Set(["alpha", "beta"]))
        for prefix in ["a", "al"] {
            let group = store.picks.filter { $0.prefix == prefix }
            #expect(group.count == 2)
            #expect(group.filter(\.isLast).map(\.key) == ["beta"])
        }
    }
}
