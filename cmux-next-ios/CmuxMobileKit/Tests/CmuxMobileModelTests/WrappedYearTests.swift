import Foundation
import Testing
@testable import CmuxMobileModel

/// cmux Wrapped counts the year from the Macs' session records only: each number on a card is checked
/// here against sessions whose answer is known, and a card without a real number is left out of the deck.
@Suite struct WrappedYearTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func date(_ month: Int, _ day: Int, hour: Int = 12, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    static func session(_ id: String, _ created: Date, harness: String = "claude", model: String? = nil,
                        cwd: String = "/Users/me/src/app", turns: Int = 3, prs: [String] = [], byAgent: Bool = false,
                        title: String? = nil, mac: String = "m1", updated: Date? = nil) -> WrappedSession {
        WrappedSession(id: id, macID: mac, harness: harness, model: model, cwd: cwd, title: title, createdAt: created,
                       updatedAt: updated ?? created, turns: turns, pullRequests: prs, startedByAgent: byAgent)
    }

    static func compute(_ sessions: [WrappedSession], snapshot: WrappedSnapshot = WrappedSnapshot()) -> WrappedYear {
        WrappedYear.compute(year: 2026, sessions: sessions, snapshot: snapshot, coverage: WrappedCoverage(read: ["Studio"]),
                            calendar: calendar)
    }

    @Test func countsOnlyThisYearsSessionsAndSplitsWhoStartedThem() {
        let year = Self.compute([
            Self.session("old", Self.date(12, 30, year: 2025), updated: Self.date(1, 2)),
            Self.session("a", Self.date(1, 5), turns: 10),
            Self.session("b", Self.date(1, 5, hour: 22), turns: 4),
            Self.session("sub", Self.date(1, 5, hour: 23), turns: 1, byAgent: true),
            Self.session("next", Self.date(1, 1, year: 2027)),
        ])
        #expect(year.chats == 2)
        #expect(year.agentSpawned == 1)
        #expect(year.allSessions == 3)
        #expect(year.turns == 15)
        // Last year's session still counts toward the days it was active this year.
        #expect(year.activeDays == 2)
        #expect(year.countedSince == Self.date(1, 5))
    }

    @Test func aSessionListedByTwoMacsCountsOnce() {
        let year = Self.compute([Self.session("a", Self.date(3, 1), mac: "m1"), Self.session("a", Self.date(3, 1), mac: "m2")])
        #expect(year.allSessions == 1)
    }

    @Test func busiestDayStreakAndGrid() {
        let year = Self.compute([
            Self.session("1", Self.date(2, 1)), Self.session("2", Self.date(2, 2)), Self.session("3", Self.date(2, 3)),
            Self.session("4", Self.date(2, 3, hour: 15)), Self.session("5", Self.date(5, 9)), Self.session("6", Self.date(5, 9)),
            Self.session("7", Self.date(5, 9)),
        ])
        #expect(year.busiestDay?.date == Self.calendar.startOfDay(for: Self.date(5, 9)))
        #expect(year.busiestDay?.sessions == 3)
        #expect(year.longestStreak?.days == 3)
        #expect(year.longestStreak?.start == Self.calendar.startOfDay(for: Self.date(2, 1)))
        #expect(year.longestStreak?.end == Self.calendar.startOfDay(for: Self.date(2, 3)))
        #expect(year.dayGrid.count == 365)
        #expect(year.dayGrid.filter { $0 }.count == 4)
        #expect(year.months[1] == 4 && year.months[4] == 3)
        #expect(year.busiestMonth == 1)
    }

    @Test func aTiedBusiestDayIsTheEarlierOne() {
        let year = Self.compute([Self.session("1", Self.date(4, 2)), Self.session("2", Self.date(3, 7))])
        #expect(year.busiestDay?.date == Self.calendar.startOfDay(for: Self.date(3, 7)))
    }

    @Test func peakHourAndPersona() {
        let year = Self.compute([Self.session("1", Self.date(1, 1, hour: 23)), Self.session("2", Self.date(1, 2, hour: 23)),
                                 Self.session("3", Self.date(1, 3, hour: 9))])
        #expect(year.peakHour == 23)
        #expect(WrappedDeck.persona(peakHour: 23).title == "Late-Night Hacker")
        #expect(WrappedDeck.persona(peakHour: 2).title == "Night Owl")
        #expect(WrappedDeck.persona(peakHour: 7).title == "Early Riser")
        #expect(WrappedDeck.persona(peakHour: 21).title == "Evening Builder")
    }

    @Test func ranksProjectsAgentsAndModels() {
        let year = Self.compute([
            Self.session("1", Self.date(1, 1), harness: "claude", model: "claude-opus-4-5-20251101", cwd: "/Users/me/src/cmux/worktrees/ios"),
            Self.session("2", Self.date(1, 2), harness: "claude", model: "claude-opus-4-5", cwd: "/Users/me/src/cmux"),
            Self.session("3", Self.date(1, 3), harness: "codex", model: "gpt-5.2-codex", cwd: "/Users/me/.wt/checkouts/site/fix"),
        ])
        #expect(year.projects.map(\.name) == ["cmux", "site"])
        #expect(year.projects.first?.count == 2)
        #expect(year.projectCount == 2)
        #expect(year.agents.map(\.name) == ["Claude Code", "Codex"])
        #expect(year.models.map(\.name) == ["claude-opus-4-5", "gpt-5.2-codex"])
        #expect(abs((year.agents.first?.share ?? 0) - 2.0 / 3.0) < 0.0001)
    }

    @Test func projectNames() {
        #expect(WrappedYear.projectName(cwd: "/Users/me/src/app") == "app")
        #expect(WrappedYear.projectName(cwd: "/Users/me/src/app/worktrees/feature") == "app")
        #expect(WrappedYear.projectName(cwd: "/Users/me/.wt/checkouts/hq/branch") == "hq")
        #expect(WrappedYear.projectName(cwd: "/Users/me") == nil)
        #expect(WrappedYear.projectName(cwd: "/") == nil)
        #expect(WrappedYear.projectName(cwd: "") == nil)
    }

    @Test func pullRequestsAreDistinctAndRankedByRepository() {
        let year = Self.compute([
            Self.session("1", Self.date(1, 1), prs: ["https://github.com/acme/app/pull/1", "https://github.com/acme/app/pull/2"]),
            Self.session("2", Self.date(1, 2), prs: ["https://github.com/acme/app/pull/2", "https://github.com/acme/site/pull/9"]),
            Self.session("3", Self.date(1, 3), prs: ["not a url"]),
        ])
        #expect(year.pullRequests == 4)
        #expect(year.topPullRequestRepo?.name == "acme/app")
        #expect(year.topPullRequestRepo?.count == 2)
    }

    @Test func firstAndLongestChat() {
        let year = Self.compute([
            Self.session("sub", Self.date(1, 1), byAgent: true, title: "subagent"),
            Self.session("a", Self.date(1, 2), turns: 5, title: "  Set up the repo  "),
            Self.session("b", Self.date(2, 2), turns: 80, title: "Long one"),
            Self.session("c", Self.date(3, 2), turns: 2, title: nil),
        ])
        #expect(year.firstChat?.title == "Set up the repo")
        #expect(year.longestChat?.title == "Long one")
        #expect(year.longestChat?.turns == 80)
    }

    @Test func theDeckLeavesOutCardsWithNoNumber() {
        let one = Self.compute([Self.session("a", Self.date(6, 1), turns: 0)])
        #expect(WrappedDeck.cards(for: one) == [.intro, .agents, .clock, .projects, .harnesses, .firstChat, .summary])

        let rich = Self.compute([
            Self.session("a", Self.date(6, 1), model: "m", prs: ["https://github.com/o/r/pull/1"]),
            Self.session("b", Self.date(6, 1)), Self.session("c", Self.date(6, 2)), Self.session("d", Self.date(7, 2)),
        ], snapshot: WrappedSnapshot(macs: 1, workspaces: 2, terminals: 3))
        #expect(WrappedDeck.cards(for: rich) == [.intro, .agents, .turns, .rhythm, .busiestDay, .streak, .clock, .projects,
                                                 .harnesses, .models, .pullRequests, .firstChat, .setup, .summary])
    }

    @Test func anEmptyYearGetsTheDayOneDeck() {
        let empty = Self.compute([Self.session("old", Self.date(5, 5, year: 2025))])
        #expect(empty.isEmpty)
        #expect(empty.peakHour == nil)
        #expect(WrappedDeck.cards(for: empty) == [.intro, .fresh, .summary])
        let withSetup = Self.compute([], snapshot: WrappedSnapshot(macs: 1, workspaces: 1))
        #expect(WrappedDeck.cards(for: withSetup) == [.intro, .fresh, .setup, .summary])
    }

    @Test func agentAndModelNames() {
        #expect(WrappedYear.agentName("claude-sr2") == "Claude Code")
        #expect(WrappedYear.agentName("codex-acp") == "Codex")
        #expect(WrappedYear.agentName("my_agent") == "My agent")
        #expect(WrappedYear.modelName("claude-sonnet-4-5-20250929") == "claude-sonnet-4-5")
        #expect(WrappedYear.modelName("  ") == nil)
    }

    /// The loader reads every page of each readable Mac, names the Macs it could not read, and says
    /// "unreachable" only when it read none.
    @MainActor @Test func loaderReadsEveryPageAndNamesMissingMacs() async {
        final class Pages: WrappedSessionSource {
            var asked: [String?] = []
            func canReadWrappedSessions(on macID: String) -> Bool { macID == "m1" }
            func wrappedSessions(on macID: String, cursor: String?) async throws -> (sessions: [WrappedSession], next: String?) {
                asked.append(cursor)
                let id = cursor ?? "0"
                return ([WrappedYearTests.session(id, WrappedYearTests.date(1, 1))], cursor == nil ? "1" : nil)
            }
        }
        let pages = Pages()
        let loader = WrappedLoader()
        await loader.load(source: pages, macs: [("m1", "Studio"), ("m2", "Laptop")], snapshot: WrappedSnapshot(),
                          year: 2026, calendar: Self.calendar)
        #expect(pages.asked == [nil, "1"])
        guard case .loaded(let year) = loader.state else {
            Issue.record("not loaded: \(loader.state)")
            return
        }
        #expect(year.allSessions == 2)
        #expect(year.coverage.read == ["Studio"])
        #expect(year.coverage.missing == ["Laptop"])

        // A read cancelled partway counts nothing and goes back to idle, so the next showing reads again
        // (it once stayed "reading…" forever when the view that started it was rebuilt).
        let cut = WrappedLoader()
        let reading = Task { await cut.load(source: pages, macs: [("m1", "Studio")], snapshot: WrappedSnapshot(), year: 2026) }
        reading.cancel()
        await reading.value
        #expect(cut.state == .idle)

        let none = WrappedLoader()
        await none.load(source: pages, macs: [("m2", "Laptop")], snapshot: WrappedSnapshot(), year: 2026)
        #expect(none.state == .unreachable(macs: 1))
        await none.load(source: nil, macs: [], snapshot: WrappedSnapshot(), year: 2026)
        #expect(none.state == .unreachable(macs: 0))
    }

    /// The unreachable screen retries on its own (no Try Again button): 2 s doubling to a 30 s cap, jittered 0.8 to 1.2.
    @Test func retryDelayBacksOffWithJitterAndACap() {
        #expect(WrappedLoader.retryDelay(attempt: 0, jitter: 0.5) == 2)
        #expect(WrappedLoader.retryDelay(attempt: 1, jitter: 0.5) == 4)
        #expect(WrappedLoader.retryDelay(attempt: 3, jitter: 0.5) == 16)
        #expect(WrappedLoader.retryDelay(attempt: 4, jitter: 0.5) == 30)
        #expect(WrappedLoader.retryDelay(attempt: 40, jitter: 0.5) == 30)
        #expect(WrappedLoader.retryDelay(attempt: 0, jitter: 0) == 1.6)
        #expect(abs(WrappedLoader.retryDelay(attempt: 4, jitter: 1) - 36) < 1e-9)
        #expect(WrappedLoader.retryDelay(attempt: -1, jitter: 7) == WrappedLoader.retryDelay(attempt: 0, jitter: 1))
    }

    /// A quiet retry behind the unreachable screen never shows "reading…": the screen stays until a Mac answers,
    /// then the year replaces it.
    @MainActor @Test func aQuietRetryKeepsTheUnreachableScreenUntilAMacAnswers() async {
        final class Flaky: WrappedSessionSource {
            var up = false
            var seen: [WrappedLoader.State] = []
            weak var loader: WrappedLoader?
            func canReadWrappedSessions(on macID: String) -> Bool { true }
            func wrappedSessions(on macID: String, cursor: String?) async throws -> (sessions: [WrappedSession], next: String?) {
                if let loader { seen.append(loader.state) }
                guard up else { throw CancellationError() }
                return ([WrappedYearTests.session("a", WrappedYearTests.date(2, 2))], nil)
            }
        }
        let mac = Flaky()
        let loader = WrappedLoader()
        mac.loader = loader
        await loader.load(source: mac, macs: [("m1", "Studio")], snapshot: WrappedSnapshot(), year: 2026, calendar: Self.calendar)
        #expect(loader.state == .unreachable(macs: 1))
        mac.seen = []
        await loader.load(source: mac, macs: [("m1", "Studio")], snapshot: WrappedSnapshot(), year: 2026,
                          calendar: Self.calendar, quiet: true)
        #expect(loader.state == .unreachable(macs: 1))
        #expect(mac.seen == [.unreachable(macs: 1)])
        mac.up = true
        await loader.load(source: mac, macs: [("m1", "Studio")], snapshot: WrappedSnapshot(), year: 2026,
                          calendar: Self.calendar, quiet: true)
        guard case .loaded(let year) = loader.state else {
            Issue.record("not loaded: \(loader.state)")
            return
        }
        #expect(year.allSessions == 1)
        #expect(mac.seen.allSatisfy { $0 == .unreachable(macs: 1) })
    }
}
