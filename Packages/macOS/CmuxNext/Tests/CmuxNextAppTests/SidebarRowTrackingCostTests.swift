import CmuxNextAgentActivity
import CmuxNextBridge
@testable import CmuxNextSidebar
import Foundation
import Testing
@testable import CmuxNextApp

/// 2026-12-04, sidebar row flush by symbol in a session of about 1,100 workspaces: a quarter of the flush was the
/// observation bookkeeping of the rows it mapped. Each batched row is observed in two parts, its stage (what the face
/// rules read: the tabs, their titles and flags) and its finish (the row's assembly: lanes, turns, favicons). A change
/// that one part read (an agent's lane state, read only by the finish) mapped the whole row again: the stage's
/// registration, still armed, was cancelled and made again, its tabs encoded again and the rules called again.
///
/// A change the finish alone read maps the row with its kept stage: one registration (its finish), no encoding and
/// no rules call. A change the stage read maps it whole: two registrations. Counted in sessions of 200 and 1,200
/// agent workspaces through the feed and the app's lane mapping (`SidebarSharedReadWakeTests.Fixture`): rows mapped
/// (`row_maps`), rows sent (`onChange`), registrations (`SidebarRowFeed.registrations`), rules calls
/// (`row_batch_runs`) and wakes (`ObservationWakes`). Prints one `SIDEBAR-ROW-TRACKING` line per case and size.
@MainActor @Suite(.serialized) struct SidebarRowTrackingCostTests {
    typealias Fixture = SidebarSharedReadWakeTests.Fixture
    /// The most registrations one mapping of one row may arm: its stage and its finish.
    static let registrationsPerMap = 2
    static let acted = 7

    struct Run: Equatable, CustomStringConvertible {
        var mapped = 0, sent = 0, registrations = 0, ruleCalls = 0, wakes = 0
        var description: String {
            "mapped \(mapped) sent \(sent) registrations \(registrations) rule calls \(ruleCalls) wakes \(wakes)"
        }
    }

    /// `changes` one after the other, each with its frame, on a fixture of `size`: their totals, and how many times each
    /// row was sent, by whether it is the acted row.
    static func run(size: Int, _ changes: [(Fixture) -> Void]) -> (run: Run, acted: Int, others: Int) {
        let fixture = Fixture(count: size)
        defer { fixture.feed.reset() }
        var total = Run(), sent: [SidebarWorkspaceID: Int] = [:]
        let acted = fixture.row(Self.acted)?.id
        #expect(acted != nil, "fixture: no row for workspace \(Self.acted)")
        fixture.feed.onChange = { rows in for row in rows { sent[row.id, default: 0] += 1 } }
        for change in changes {
            let counted = fixture.counted { change(fixture) }
            total.mapped += counted.counters["row_maps"] ?? 0
            total.ruleCalls += counted.counters["row_batch_runs"] ?? 0
            total.registrations += counted.registrations
            total.wakes += counted.wakes
        }
        total.sent = sent.values.reduce(0, +)
        let own = acted.flatMap { sent[$0] } ?? 0
        return (total, own, total.sent - own)
    }

    /// One agent's lane flips between idle and working 5 times: its row is mapped and sent 5 times (its Done pill goes
    /// and comes), no other row is mapped, and each map arms its finish's observation alone, calls no rules.
    @Test(.timeLimit(.minutes(3)))
    func oneRowsStatusFiveTimesMapsThatRowFiveTimes() throws {
        var runs: [Int: Run] = [:]
        for size in SidebarSharedReadWakeTests.sizes {
            let flips: [(Fixture) -> Void] = (1...5).map { k in { (fixture: Fixture) in fixture.lanes.set("s-\(Self.acted)", Fixture.lane(Self.acted, working: k % 2 == 1)) } }
            let (run, acted, others) = Self.run(size: size, flips)
            print("SIDEBAR-ROW-TRACKING status x5 n=\(size) | \(run)")
            #expect(run.mapped == 5, "5 changes of one row's lane with \(size) rows mapped \(run.mapped) rows")
            #expect(acted == 5 && others == 0, "the row was sent \(acted) times, other rows \(others) times")
            #expect(run.registrations <= Self.registrationsPerMap * run.mapped, "\(run.registrations) registrations for \(run.mapped) maps")
            #expect(run.registrations == run.mapped, "a lane change re-armed the row's stage: \(run)")
            #expect(run.ruleCalls == 0, "a lane change encoded the row and called the face rules again: \(run)")
            runs[size] = run
        }
        #expect(runs[SidebarSharedReadWakeTests.sizes[0]] == runs[SidebarSharedReadWakeTests.sizes[1]], "costs differ by size: \(runs)")
    }

    /// One chat's title changes 5 times (the stage reads it): its row is mapped whole 5 times, one rules call and at
    /// most two registrations each, and no other row is mapped.
    @Test(.timeLimit(.minutes(3)))
    func oneRowsTitleFiveTimesMapsThatRowWholeFiveTimes() throws {
        var runs: [Int: Run] = [:]
        for size in SidebarSharedReadWakeTests.sizes {
            let titles: [(Fixture) -> Void] = (1...5).map { k in { (fixture: Fixture) in
                fixture.store.apply(snapshot: Fixture.tree(count: fixture.count, titles: [Self.acted: "Step \(k)"]))
            } }
            let (run, _, others) = Self.run(size: size, titles)
            print("SIDEBAR-ROW-TRACKING title x5 n=\(size) | \(run)")
            #expect(run.mapped == 5, "5 title changes of one chat with \(size) rows mapped \(run.mapped) rows")
            #expect(others == 0, "other rows were sent \(others) times")
            #expect(run.registrations <= Self.registrationsPerMap * run.mapped, "\(run.registrations) registrations for \(run.mapped) maps")
            #expect(run.ruleCalls == 5, "rules calls: \(run)")
            runs[size] = run
        }
        #expect(runs[SidebarSharedReadWakeTests.sizes[0]] == runs[SidebarSharedReadWakeTests.sizes[1]], "costs differ by size: \(runs)")
    }
}
