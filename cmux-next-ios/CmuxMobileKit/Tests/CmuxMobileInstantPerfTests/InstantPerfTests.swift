import CmuxMobileAgentChat
import CmuxMobileChief
@testable import CmuxMobileLive
import CmuxMobileTransport
import Foundation
import Testing

// The instant-list bench (Leo, 2026-11-10: "to load in my God sessions, it needs to be the exact
// same, or I mean, close enough to the exact same as the small sessions"). Each test measures one
// metric on the SMALL and the GOD fixture (InstantPerfFixtures.swift) side by side, reports it
// (`INSTANTPERF {json}`, InstantPerfReport.swift) and asserts its budget (3x target) and the
// ratio rule (god at most 1.2x max(small, 1 ms)). Red on base where declared `knownRed`. The
// small case's budget only warns unless CMUX_INSTANT_PERF_STRICT=1 (a quiet harness).
//
// a. home_list_first_screen   the first window's `home-inbox` reply bytes (what a windowing host
//                              sends: 20 rows and the list's total) to the list the first screen
//                              draws (`MacHomeReply`, `MacHomeList`). Lists of 20 vs 5,000 rows. 16 ms.
// b. home_list_one_row_update  one row changes in a list of N: the `ids` read's reply parsed, put in
//                              place (`MacHomeRows.apply`) and the list patched (`MacHomeList.Memo`). 4 ms.
// (The chat metrics c-h left with the phone's agent chats.)
//
// The suite is serialized and CI runs this target on its own (no other suite on the cores).
// Numbers are from a Debug build (`swift test`, `xcodebuild test`), as the kit's tests build.
//
// Run: swift test --package-path cmux-next-ios/CmuxMobileKit --filter CmuxMobileInstantPerfTests
//      CMUX_INSTANT_PERF_OUT=/tmp/instant-perf.jsonl adds a JSONL report; CMUX_INSTANT_PERF_RUNS=N
//      changes the number of measured runs (default 5, after one warm-up).
// Docs: cmux-next-ios/design/instant-perf.md

@MainActor
@Suite("Instant list perf: small vs god", .serialized)
struct InstantPerfTests {
    static let summary = AgentSessionSummary(id: "s7", name: "Fix", harness: "codex", agentName: "Codex", cwd: "/tmp/w",
                                             workspaceTitle: "w", macName: "mini")

    // MARK: Home list

    /// The `data` of a `home-inbox` reply line.
    static func inboxData(_ wire: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: wire) as? [String: Any]
        return object?["data"] as? [String: Any] ?? [:]
    }

    @Test("home_list_first_screen")
    func homeListFirstScreen() async throws {
        func firstScreen(_ size: InstantPerfSize) throws -> Duration {
            let wire = HomeInboxFixture.firstWindowWire(size)
            var list: MacHomeList?
            var reply: MacHomeReply?
            let elapsed = try ContinuousClock().measure {
                let read = try MacHomeReply(line: wire)
                reply = read
                list = MacHomeList(read.rows)
            }
            let shown = (list?.pinned.count ?? 0) + (list?.rows.count ?? 0)
            let count = HomeInboxFixture.rowCount(size)
            #expect(shown == min(count, MacHomeRows.firstWindow), "the first screen lost rows: \(shown)")
            if case .window(_, _, let total) = reply {
                #expect(total == count, "the window does not know the list's size")
            } else {
                Issue.record("not a window: \(String(describing: reply))")
            }
            return elapsed
        }
        /// The whole list behind the first screen (one read, off the main actor in the app): reported, not timed against the target.
        func wholeList(_ size: InstantPerfSize) async throws -> Double {
            let wire = HomeInboxFixture.wire(size)
            return InstantPerfReport.median(try await InstantPerfReport.sample(runs: 3) {
                try ContinuousClock().measure { _ = MacHomeList(try MacHomeReply(line: wire).rows) }
            })
        }
        // Their runs in turn (one warm-up each), so a busy spell on a shared host slows both sides
        // of the ratio, not only the one timed second (docs: timing on a busy host).
        _ = try firstScreen(.small)
        _ = try firstScreen(.god)
        var small: [Double] = []
        var god: [Double] = []
        for _ in 0..<max(InstantPerfReport.defaultRuns, 1) {
            small.append(InstantPerfReport.ms(try firstScreen(.small)))
            god.append(InstantPerfReport.ms(try firstScreen(.god)))
        }
        let godWhole = try await wholeList(.god)
        InstantPerfReport.record(
            "home_list_first_screen", target: 16, small: small, god: god,
            note: String(format: "first window %ld B (20 of 20 rows) vs %ld B (20 of 5,000 rows); the whole god list (%ld B) follows off the main actor: %.1f ms",
                         HomeInboxFixture.firstWindowWire(.small).count, HomeInboxFixture.firstWindowWire(.god).count,
                         HomeInboxFixture.wire(.god).count, godWhole))
    }

    /// The small and the god first windows must differ in the list behind them alone (its
    /// `total`, its pins, its dates), never in what their 20 rows say: `home_list_first_screen`
    /// and its under-load twin time the two side by side, and the time to read a window follows
    /// its previews' bytes. When each list drew its previews from its own seed, the god window
    /// carried 17.3 KB against the small one's 13.4 KB and the bench read that as god 1.33x to
    /// 1.47x of small (iOS simulator, kit run 45000194533) with no cost of the 5,000 rows in it.
    /// `HomeInboxFixture.rows` now draws a preview from its row's index; this keeps it so.
    @Test("the small and the god first windows say the same words")
    func firstWindowsSayTheSame() {
        func previews(_ size: InstantPerfSize) -> [String] {
            HomeInboxFixture.rows(size).prefix(MacHomeRows.firstWindow).map { $0["preview"] as? String ?? "" }
        }
        let small = previews(.small)
        let god = previews(.god)
        let bytes = (small: small.reduce(0) { $0 + $1.utf8.count }, god: god.reduce(0) { $0 + $1.utf8.count })
        #expect(small == god, "the first windows' previews differ: small \(bytes.small) B, god \(bytes.god) B")
        let wire = (small: HomeInboxFixture.firstWindowWire(.small).count, god: HomeInboxFixture.firstWindowWire(.god).count)
        #expect(abs(wire.god - wire.small) * 20 <= wire.small, "the first windows' bytes differ by over 5%: small \(wire.small) B, god \(wire.god) B")
    }

    @Test("home_list_one_row_update")
    func homeListOneRowUpdate() async throws {
        /// The rows before one conversation in the middle of the list changes in place (a Chief
        /// starts typing, a message is read, a mark is set), and the reply to the feed's `ids`
        /// read of it: that row alone at its index, and the list's total.
        func change(_ size: InstantPerfSize) -> (before: [MacHomeRow], id: String, reply: Data) {
            let wire = HomeInboxFixture.rows(size)
            let before = MacHomeRow.rows(fromHomeInbox: ["rows": wire])
            let mid = wire.count / 2
            var row = wire[mid]
            row["unread"] = ((row["unread"] as? Int) ?? 0) + 1
            row["preview"] = "Typing: the relay is back, 24 tests pass."
            row["index"] = mid
            return (before, before[mid].id, HomeInboxFixture.encode([row], ["total": wire.count]))
        }
        /// What the feed does on that change: the `ids` reply parsed, the row put in place in the
        /// feed's rows, and Home's list patched by the memo (keyed on the rows' revision).
        func update(_ size: InstantPerfSize) async throws -> (runs: [Double], memo: Double) {
            let fixture = change(size)
            var memoTimes: [Double] = []
            let runs = try await InstantPerfReport.sample {
                // The feed's own rows (not shared with the fixture, as the feed holds them).
                var rows = fixture.before.map { $0 }
                let memo = MacHomeList.Memo()
                _ = memo.list(rows, query: "", unreadOnly: false, version: .init(rows: 1))
                var list: MacHomeList?
                var memoTime = Duration.zero
                let elapsed = try ContinuousClock().measure {
                    guard case .named(let found, _, _) = try MacHomeReply(line: fixture.reply) else { return }
                    let inPlace = MacHomeRows.apply(found, asked: [fixture.id], complete: true, to: &rows)
                    let start = ContinuousClock.now
                    list = memo.list(rows, query: "", unreadOnly: false, version: .init(rows: 2),
                                     change: inPlace.map { MacHomeRows.Change(revision: 2, indices: $0) })
                    memoTime = start.duration(to: .now)
                }
                memoTimes.append(InstantPerfReport.ms(memoTime))
                #expect(memo.builds == 1 && memo.patches == 1, "the list was built again: \(memo.builds) builds")
                #expect(list?.rows.contains { $0.preview.hasPrefix("Typing:") } == true)
                #expect(rows.count == fixture.before.count)
                return elapsed
            }
            return (runs, InstantPerfReport.median(memoTimes))
        }
        let small = try await update(.small)
        let god = try await update(.god)
        InstantPerfReport.record(
            "home_list_one_row_update", target: 4, small: small.runs, god: god.runs,
            note: String(format: "row N/2 changes in place; timed: the ids read's reply (%ld B), the row put in place, the list patched. The memo alone: small %.3f ms, god %.3f ms",
                         change(.god).reply.count, small.memo, god.memo))
    }

    // MARK: Agent chat

    /// Waits, with the main actor free, until `done`, for at most `timeout`. Polls every 0.1 ms:
    /// fine enough for the targets, and leaves the cores to the work being timed.
    static func waitUntil(_ timeout: Duration = .seconds(120), _ done: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !done() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .microseconds(100)) // test: polls the condition until a deadline
        }
        return true
    }

    static func mb(_ bytes: Int) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }

    static func p95(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .nan }
        return sorted[max(Int((Double(sorted.count) * 0.95).rounded(.up)) - 1, 0)]
    }
}
