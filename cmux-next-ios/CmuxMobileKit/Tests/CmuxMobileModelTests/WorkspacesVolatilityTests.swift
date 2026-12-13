#if DEBUG
import Foundation
import Testing
@testable import CmuxMobileModel

/// The volatility bench's replayed Mac (verify/volatility/README.md): the same profile, row count
/// and seed give the same events, the rates hold over a minute, and the list it publishes stays a
/// valid Mac sidebar (unique ids, consecutive sidebar indexes, groups in their slots).
@Suite struct WorkspacesVolatilityTests {
    @Test func sameSeedSameStream() {
        var a = WorkspacesVolatility(profile: .heavy, count: 545, seed: 7)
        var b = WorkspacesVolatility(profile: .heavy, count: 545, seed: 7)
        #expect(a.workspaces() == b.workspaces())
        for _ in 0..<200 {
            let x = a.tick(), y = b.tick()
            #expect(x.changed == y.changed)
            #expect(x.removed == y.removed)
            #expect(x.rows == y.rows)
            #expect(x.whole == y.whole)
        }
    }

    /// Seeds next to each other give streams that differ throughout (not one stream a draw later).
    @Test func anotherSeedAnotherStream() {
        var a = WorkspacesVolatility(profile: .steady, count: 545, seed: 1)
        var b = WorkspacesVolatility(profile: .steady, count: 545, seed: 2)
        var differ = 0
        for _ in 0..<40 {
            let x = a.tick(), y = b.tick()
            if x.changed != y.changed { differ += 1 }
        }
        #expect(differ > 30)
    }

    @Test(arguments: WorkspacesVolatility.Profile.allCases)
    func aMinuteHoldsTheProfilesRates(_ profile: WorkspacesVolatility.Profile) {
        var replay = WorkspacesVolatility(profile: profile, count: 545, seed: 1)
        var counts: [WorkspacesVolatility.Kind: Int] = [:]
        for _ in 0..<Int(WorkspacesVolatility.ticksPerSecond * 60) {
            for (kind, n) in replay.tick().counts { counts[kind, default: 0] += n }
        }
        let rates = WorkspacesVolatility.Rates.of(profile)
        for (kind, rate) in rates.perSecond {
            // Every event found a row to act on (within one: a rate's last fraction may carry over).
            #expect(abs(Double(counts[kind] ?? 0) - rate * 60) <= 1, "\(profile) \(kind): \(counts[kind] ?? 0) of \(rate * 60)")
        }
    }

    @Test(arguments: [545, 5000])
    func theListStaysAValidSidebar(_ count: Int) {
        var replay = WorkspacesVolatility(profile: .burst, count: count, seed: 3)
        #expect(replay.workspaces().count == count)
        var rows = replay.workspaces()
        for _ in 0..<100 {
            let tick = replay.tick()
            if let whole = tick.whole { rows = whole }
        }
        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(rows.map(\.sidebarIndex) == rows.indices.map { Optional($0) })
        // A group's members are consecutive (one slot each), and every row is on the bench's Mac.
        var seen: [String] = []
        for row in rows {
            guard let group = row.group?.id else { continue }
            if seen.last != group {
                #expect(!seen.contains(group), "group \(group) split")
                seen.append(group)
            }
        }
        #expect(rows.allSatisfy { $0.macID == WorkspacesVolatility.macID })
    }

    @Test func steadyRunsItsAgentsAndChangesValuesInPlace() {
        var replay = WorkspacesVolatility(profile: .steady, count: 545, seed: 1)
        #expect(replay.workspaces().filter(\.isWorking).count == 40)
        var inPlace = 0
        var whole = 0
        for _ in 0..<200 {
            let tick = replay.tick()
            if tick.whole == nil, !tick.rows.isEmpty { inPlace += 1 }
            if tick.whole != nil { whole += 1 }
        }
        // 40 status lines a second change in place; about one turn a second ends and moves its row.
        #expect(inPlace > whole)
        #expect(whole > 0)
    }

    @Test func aRowThatNeedsYouMovesToTheTopOfItsGroup() {
        var replay = WorkspacesVolatility(profile: .heavy, count: 545, seed: 5)
        for _ in 0..<800 {
            let asking = Set(replay.workspaces().filter(\.needsAttention).map(\.id))
            let tick = replay.tick()
            // One Needs You and nothing else that moves rows to a group's top after it (the Mac's `moves_to_top`).
            guard tick.counts[.needsYou] == 1, tick.counts[.groupMove] == nil, tick.counts[.reorder] == nil,
                  tick.counts[.create] == nil, let whole = tick.whole,
                  let row = whole.first(where: { $0.needsAttention && !asking.contains($0.id) }) else { continue }
            if let group = row.group?.id {
                #expect(whole.first { $0.group?.id == group }?.id == row.id)
            } else {
                #expect(whole.first?.id == row.id)
            }
            return
        }
        Issue.record("no lone Needs You event in 40 s of heavy")
    }
}
#endif
