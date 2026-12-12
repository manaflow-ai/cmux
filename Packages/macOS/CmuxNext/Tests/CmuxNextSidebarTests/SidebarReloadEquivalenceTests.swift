import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// After any run of model changes, the sidebar list shows what a full reload of the model would show (large-session
/// stress, sidebar reload by delta, step S0: the correctness floor a reload by delta must keep, and the splices of
/// today must already pass).
///
/// One long-lived model, `SidebarView` and window take a seeded run of operations, each through the entry point the
/// App uses (`SidebarModel.setSections`, `patchWorkspaces`, the header's `toggleCollapse`, `select`, the filter text,
/// the grouping setting, a scroll): `ReloadEquivKind` lists them. After EVERY operation, and part way through the ones
/// made of several steps, with the list left as it is (`SidebarReloadEquivalenceChecks.swift`):
///
/// 1. `list.displayed` equals a fresh `SidebarLayout.make` of the list's own sections, metrics and options, row for
///    row and field for field, with the layout's height, gap and chat block tops;
/// 2. the layout's key index gives every row by its key, at its position;
/// 3. once motion is over, every realized row view is at its row's frame, no view stands for a key the layout does
///    not list, and every row in the visible rect has a view.
///
/// Every `heavyEvery` operations, and after the last: a fresh model given the same sections and state, in a fresh
/// `SidebarView` and window, must show the same layout, hold the same row caches, and have configured the visible
/// rows' views with the same content.
///
/// A failure stops its run and names the size, the seed, the operation's index and kind and what the operation did,
/// then the first difference with both values, then the command line that replays it. The generator is SplitMix64
/// (`ReloadEquivRandom`), never the system's: the same seed gives the same operations on every machine.
///
/// The run ends with one line per kind of operation, from `SidebarPerfCounters` over that kind's operations (the
/// checks' own work is not counted): `EQUIV rows=N kind=K ops=n full=F layout_rows=S ...`. `full` is the reloads that
/// laid out every row (`list_reloads_full`), so the same run shows which kinds are full today; `reasons=` says why.
///
/// Sizes and budget. A plain run takes 200 and 1,500 workspaces; 15,000 runs when asked (`CMUX_EQUIV_ROWS=200,1500,15000`),
/// since it holds the main thread for minutes in a build that is not optimised. The budget is about 2 minutes of a Debug build for each size. Nothing compiled where this was
/// written, so the counts below are an estimate from the reload costs `SidebarReloadCostTests` measures (a full reload
/// near 1 s in Debug at 15,000 workspaces, in proportion below), not a measurement of this suite; `CMUX_EQUIV_OPS`
/// and `CMUX_EQUIV_HEAVY` change them without a build.
///
/// - 200 workspaces: two seeds of 1,500 operations, the heavy check every 50. An operation with its checks is a few
///   milliseconds here, so this size carries the long, varied runs.
/// - 1,500 workspaces: one seed of 600 operations, the heavy check every 50. Each check makes every row's content
///   again with no cache (some tens of milliseconds).
/// - 15,000 workspaces: one seed of 80 operations, the heavy check every 40. Fewer because every operation pays a
///   full layout of 15,000 rows for its check (several for an operation of several steps) and most pay another for
///   their own reload today, about a second together; the heavy check makes a second model, window and list of
///   15,000 rows, so it runs twice. The first 33 operations are each kind once (`ReloadEquivHarness.nextKind`), so
///   this size still drives every kind.
///
/// Environment: `CMUX_EQUIV_ROWS` (sizes, comma separated), `CMUX_EQUIV_SEED` (one seed, decimal or 0x hex),
/// `CMUX_EQUIV_OPS` (operations per seed), `CMUX_EQUIV_HEAVY` (operations between heavy checks), `CMUX_EQUIV_SKIP`
/// (kinds left out, comma separated by their report names; it changes the operations a seed gives).
///
/// Run it alone: the counters and the Reduce Motion override are the process's, so another suite's list drawing at
/// the same time adds to the counts (never to a check).
@MainActor @Suite(.serialized, .timeLimit(.minutes(10)))
struct SidebarReloadEquivalenceTests {
    /// The seeds, operations per seed and heavy-check interval of one size.
    nonisolated struct Plan {
        var seeds: [UInt64]
        var operations: Int
        var heavyEvery: Int
    }

    nonisolated static func number(_ name: String) -> UInt64? {
        guard let text = ProcessInfo.processInfo.environment[name], !text.isEmpty else { return nil }
        return text.hasPrefix("0x") ? UInt64(text.dropFirst(2), radix: 16) : UInt64(text)
    }

    /// The workspaces of each list. The fixture's shape needs 200 or more.
    nonisolated static let sizes: [Int] = {
        let asked = (ProcessInfo.processInfo.environment["CMUX_EQUIV_ROWS"] ?? "").split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 >= 200 }
        return asked.isEmpty ? [200, 1_500] : asked
    }()

    /// The kinds `CMUX_EQUIV_SKIP` leaves out.
    nonisolated static let skipped: Set<ReloadEquivKind> = Set(
        (ProcessInfo.processInfo.environment["CMUX_EQUIV_SKIP"] ?? "").split(separator: ",")
            .compactMap { ReloadEquivKind(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
    )

    /// The plan of a size (the suite's comment has the reasons), then what the environment asks.
    nonisolated static func plan(_ rows: Int) -> Plan {
        var plan = if rows < 1_000 {
            Plan(seeds: [0x5EED_0200, 0x5EED_0201], operations: 1_500, heavyEvery: 50)
        } else if rows < 8_000 {
            Plan(seeds: [0x5EED_1500], operations: 600, heavyEvery: 50)
        } else {
            Plan(seeds: [0x5EED_F000], operations: 80, heavyEvery: 40)
        }
        if let seed = number("CMUX_EQUIV_SEED") { plan.seeds = [seed] }
        if let operations = number("CMUX_EQUIV_OPS") { plan.operations = Int(clamping: operations) }
        if let heavy = number("CMUX_EQUIV_HEAVY"), heavy > 0 { plan.heavyEvery = Int(clamping: heavy) }
        return plan
    }

    /// One seed's run on `h`: the first failure, with what replays it, or nil when every check passed.
    static func run(_ h: ReloadEquivHarness, _ plan: Plan) async -> String? {
        let name = "rows=\(h.rows) seed=\(h.seed)"
        await h.warmUp()
        if let failure = await h.verify("before the first operation") {
            return "EQUIV FAIL \(name) op=none kind=warm_up: the list after its first full reload\n  \(failure)"
        }
        for index in 0..<plan.operations {
            let kind = h.nextKind(index)
            h.begin(kind)
            var failure = await h.perform(kind)
            if failure == nil { failure = await h.verify("after") }
            h.end(kind)
            let heavy = index + 1 == plan.operations || (index + 1) % plan.heavyEvery == 0
            if failure == nil, heavy { failure = await h.checkAgainstFreshList() }
            guard let failure else { continue }
            let skip = h.skipped.isEmpty ? "" : " CMUX_EQUIV_SKIP=" + h.skipped.map(\.rawValue).sorted().joined(separator: ",")
            return "EQUIV FAIL \(name) op=\(index) kind=\(kind.rawValue): \(h.note)\n  \(failure)\n"
                + "  replay: CMUX_EQUIV_ROWS=\(h.rows) CMUX_EQUIV_SEED=\(h.seed) CMUX_EQUIV_OPS=\(index + 1)\(skip)"
        }
        return nil
    }

    @Test(arguments: sizes)
    func theListShowsWhatAFullReloadWouldAfterEveryOperation(rows: Int) async {
        let plan = Self.plan(rows)
        // Rows take their places in one step, as a change nobody asked for does: the one animated kind of operation
        // turns motion on for itself (`animatedThenSet`).
        let motion = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = motion }
        var total: [ReloadEquivKind: ReloadEquivHarness.Tally] = [:]
        for seed in plan.seeds {
            let h = ReloadEquivHarness(rows: rows, seed: seed)
            h.skipped = Self.skipped
            #expect(h.doc.workspaceCount == rows, "the fixture lists \(h.doc.workspaceCount) workspaces, not \(rows)")
            let failure = await Self.run(h, plan)
            h.window.close()
            for (kind, tally) in h.tallies { total[kind, default: ReloadEquivHarness.Tally()].add(tally) }
            let ran = h.tallies.values.reduce(0) { $0 + $1.ops }
            print("EQUIV-RUN rows=\(rows) seed=\(seed) ops=\(ran) planned=\(plan.operations) checks=\(h.checks) heavy_checks=\(h.heavyChecks) "
                + "holds=\(h.holds) unexpected_holds=\(h.unexpectedHolds) rounding_only=\(h.roundingOnly) "
                + "workspaces_at_end=\(h.doc.workspaceCount) result=\(failure == nil ? "pass" : "FAIL")")
            if let failure {
                print(failure)
                Issue.record("\(failure)")
            }
            // The hold operations are only a test of the calm hold if a change waited in one of them.
            let holdOperations = (h.tallies[.heldRelease]?.ops ?? 0) + (h.tallies[.scrollHold]?.ops ?? 0)
            if failure == nil, holdOperations > 0 {
                #expect(h.holds > 0, "rows=\(rows) seed=\(seed): \(holdOperations) hold operations ran and no change waited under the pointer")
            }
        }
        // Printed after a failure too: the counts of the operations that ran.
        for line in ReloadEquivHarness.reportLines(total, rows: rows) { print(line) }
    }
}
