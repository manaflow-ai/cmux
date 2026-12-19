import Foundation
import Observation

/// One story card of cmux Wrapped.
public enum WrappedCard: String, CaseIterable, Hashable, Sendable, Identifiable {
    case intro
    /// No session this year: the year starts now.
    case fresh
    case agents
    case turns
    case rhythm
    case busiestDay
    case streak
    case clock
    case projects
    case harnesses
    case models
    case pullRequests
    case firstChat
    case setup
    case summary

    public var id: String { rawValue }
}

/// The cards a year gets: only those with a real number behind them.
public enum WrappedDeck {
    public static func cards(for year: WrappedYear) -> [WrappedCard] {
        guard !year.isEmpty else {
            return [.intro, .fresh] + (year.snapshot.isEmpty ? [] : [.setup]) + [.summary]
        }
        var cards: [WrappedCard] = [.intro, .agents]
        if year.turns > 0 { cards.append(.turns) }
        if year.months.filter({ $0 > 0 }).count >= 2 { cards.append(.rhythm) }
        if let day = year.busiestDay, day.sessions > 1 { cards.append(.busiestDay) }
        if let streak = year.longestStreak, streak.days >= 2 { cards.append(.streak) }
        if year.peakHour != nil { cards.append(.clock) }
        if !year.projects.isEmpty { cards.append(.projects) }
        if !year.agents.isEmpty { cards.append(.harnesses) }
        if !year.models.isEmpty { cards.append(.models) }
        if year.pullRequests > 0 { cards.append(.pullRequests) }
        if year.firstChat != nil { cards.append(.firstChat) }
        if !year.snapshot.isEmpty { cards.append(.setup) }
        cards.append(.summary)
        return cards
    }

    /// The person's working rhythm, from the hour most sessions start.
    public static func persona(peakHour: Int) -> (title: String, line: String) {
        switch peakHour {
        case 0..<4: (title: "Night Owl", line: "Most of your agents started after midnight.")
        case 4..<9: (title: "Early Riser", line: "You had agents working before most people had coffee.")
        case 9..<12: (title: "Morning Shipper", line: "Your mornings were when the work got going.")
        case 12..<17: (title: "Afternoon Engine", line: "Your afternoons were the busiest stretch.")
        case 17..<22: (title: "Evening Builder", line: "You did your best work after hours.")
        default: (title: "Late-Night Hacker", line: "Your agents worked late into the night.")
        }
    }
}

/// Where Wrapped reads a year from: the account's Macs. The live backend reads each linked Mac's
/// acpmux; DEBUG builds can read a fixture (``WrappedFixtureSource``) for previews and captures.
@MainActor
public protocol WrappedSessionSource: AnyObject, Sendable {
    /// The Macs whose sessions can be read now.
    func canReadWrappedSessions(on macID: String) -> Bool
    /// One page of `macID`'s sessions (`cursor`: the previous page's next cursor) and the next cursor.
    func wrappedSessions(on macID: String, cursor: String?) async throws -> (sessions: [WrappedSession], next: String?)
}

/// Reads the year from every Mac of the account and counts it.
@MainActor
@Observable
public final class WrappedLoader {
    public enum State: Equatable {
        case idle
        /// Reading `mac` (its name), `read` sessions so far.
        case loading(mac: String, read: Int)
        case loaded(WrappedYear)
        /// No Mac of the account could be read.
        case unreachable(macs: Int)
    }

    /// Pages read per Mac at most (``pageSize`` each).
    public static let maxPages = 50
    public static let pageSize = 200

    public private(set) var state: State = .idle

    public init() {}

    /// Seconds before automatic retry `attempt` (0 first) while the unreachable screen is shown: 2 s doubling to
    /// 30 s, each scaled by 0.8 to 1.2 from `jitter` (0 to 1) so phones that lost the same Mac don't retry together.
    public nonisolated static func retryDelay(attempt: Int, jitter: Double) -> Double {
        let base = min(30, 2 * pow(2, Double(min(max(attempt, 0), 5))))
        return base * (0.8 + 0.4 * min(max(jitter, 0), 1))
    }

    /// Reads `macs` (id and name) through `source` and counts `year`. `snapshot`: the setup now.
    /// `quiet`: an automatic retry behind the unreachable screen, which stays up (no reading screen) until a Mac
    /// answers; a quiet read cut short leaves the state as it was.
    public func load(source: (any WrappedSessionSource)?, macs: [(id: String, name: String)], snapshot: WrappedSnapshot,
                     year: Int, calendar: Calendar = .current, quiet: Bool = false) async {
        guard let source else {
            state = .unreachable(macs: macs.count)
            return
        }
        var sessions: [WrappedSession] = []
        var coverage = WrappedCoverage()
        for mac in macs {
            guard source.canReadWrappedSessions(on: mac.id) else {
                coverage.missing.append(mac.name)
                continue
            }
            if !quiet { state = .loading(mac: mac.name, read: sessions.count) }
            var cursor: String?
            var pages = 0
            do {
                repeat {
                    let page = try await source.wrappedSessions(on: mac.id, cursor: cursor)
                    sessions += page.sessions
                    cursor = page.next
                    pages += 1
                    if !quiet { state = .loading(mac: mac.name, read: sessions.count) }
                } while cursor != nil && pages < Self.maxPages && !Task.isCancelled
                if cursor != nil { coverage.truncated = true }
                coverage.read.append(mac.name)
            } catch {
                coverage.missing.append(mac.name)
            }
        }
        if Task.isCancelled {
            // A read cut short counts nothing: the next load starts it again.
            if !quiet { state = .idle }
            return
        }
        guard !coverage.read.isEmpty else {
            state = .unreachable(macs: macs.count)
            return
        }
        state = .loaded(WrappedYear.compute(year: year, sessions: sessions, snapshot: snapshot, coverage: coverage,
                                            calendar: calendar))
    }
}
