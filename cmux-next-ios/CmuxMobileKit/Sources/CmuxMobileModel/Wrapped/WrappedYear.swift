import Foundation

/// cmux Wrapped: the person's year in cmux, from what their Macs' acpmux keeps of every agent session
/// (`_acpmux/sessions`) and what this phone sees of their workspaces now. Every number on a card is
/// counted from those records; a card whose number is not known is left out of the deck, never drawn
/// with a guess (``WrappedDeck``).

/// One agent session as Wrapped reads it: a row of a Mac's `_acpmux/sessions` reply.
public struct WrappedSession: Hashable, Sendable {
    public var id: String
    /// The Mac whose acpmux listed it.
    public var macID: String
    /// The harness id (`claude`, `codex`).
    public var harness: String
    /// The model it ran on last, when acpmux knows it.
    public var model: String?
    /// The session's folder on the Mac.
    public var cwd: String
    public var title: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// Completed turns (acpmux `turnCount`).
    public var turns: Int
    /// The pull request URLs its `gh pr create` calls printed.
    public var pullRequests: [String]
    /// Another chat's agent started it (a subagent, a team member), not the person.
    public var startedByAgent: Bool

    public init(id: String, macID: String, harness: String, model: String? = nil, cwd: String, title: String? = nil,
                createdAt: Date, updatedAt: Date, turns: Int = 0, pullRequests: [String] = [], startedByAgent: Bool = false) {
        self.id = id
        self.macID = macID
        self.harness = harness
        self.model = model
        self.cwd = cwd
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.turns = turns
        self.pullRequests = pullRequests
        self.startedByAgent = startedByAgent
    }
}

/// What this phone sees of the person's setup now (not a yearly number: the cards say "right now").
public struct WrappedSnapshot: Hashable, Sendable {
    public var macs: Int
    public var workspaces: Int
    public var terminals: Int
    public var agentTabs: Int
    public var browsers: Int

    public init(macs: Int = 0, workspaces: Int = 0, terminals: Int = 0, agentTabs: Int = 0, browsers: Int = 0) {
        self.macs = macs
        self.workspaces = workspaces
        self.terminals = terminals
        self.agentTabs = agentTabs
        self.browsers = browsers
    }

    public var isEmpty: Bool { macs == 0 && workspaces == 0 && terminals == 0 && agentTabs == 0 && browsers == 0 }

    /// The setup of `workspaces` across `macs` Macs.
    public static func of(workspaces: [Workspace], macs: Int) -> WrappedSnapshot {
        var snapshot = WrappedSnapshot(macs: macs, workspaces: workspaces.count)
        for workspace in workspaces {
            for stub in workspace.tabStubs {
                switch stub.kind {
                case .terminal: snapshot.terminals += 1
                case .agent: snapshot.agentTabs += 1
                case .browser, .simulator: snapshot.browsers += 1
                }
            }
        }
        return snapshot
    }
}

/// Which Macs answered: the year is theirs only.
public struct WrappedCoverage: Hashable, Sendable {
    /// Names of the Macs whose sessions were read.
    public var read: [String]
    /// Names of the account's Macs that could not be read (offline, not linked).
    public var missing: [String]
    /// A Mac had more sessions than Wrapped reads (``WrappedLoader/maxPages``).
    public var truncated: Bool

    public init(read: [String] = [], missing: [String] = [], truncated: Bool = false) {
        self.read = read
        self.missing = missing
        self.truncated = truncated
    }

    public var isPartial: Bool { !missing.isEmpty || truncated }
}

/// A name and its count, ranked.
public struct WrappedRank: Hashable, Sendable, Identifiable {
    public var name: String
    public var count: Int
    /// Its share of the whole, 0...1.
    public var share: Double
    public var id: String { name }

    public init(name: String, count: Int, share: Double) {
        self.name = name
        self.count = count
        self.share = share
    }
}

/// The year, counted.
public struct WrappedYear: Hashable, Sendable {
    public var year: Int
    /// Sessions the person started this year.
    public var chats: Int
    /// Sessions their agents started this year (subagents, team members).
    public var agentSpawned: Int
    /// Turns of this year's sessions.
    public var turns: Int
    /// Sessions started per month, January first (12 values).
    public var months: [Int]
    /// Sessions started per hour of day, midnight first (24 values).
    public var hours: [Int]
    /// Sessions started per weekday, Sunday first (7 values).
    public var weekdays: [Int]
    /// The day the most sessions started, and how many.
    public var busiestDay: (date: Date, sessions: Int)?
    /// Days with a session started or active.
    public var activeDays: Int
    /// The longest run of consecutive active days.
    public var longestStreak: (days: Int, start: Date, end: Date)?
    /// Each day of the year: whether it was active (index 0 is January 1).
    public var dayGrid: [Bool]
    public var projects: [WrappedRank]
    public var projectCount: Int
    public var agents: [WrappedRank]
    public var models: [WrappedRank]
    /// Distinct pull requests this year's sessions opened.
    public var pullRequests: Int
    /// The repository most of them went to (`owner/repo`).
    public var topPullRequestRepo: WrappedRank?
    /// The first session of the year.
    public var firstChat: (title: String, date: Date, harness: String)?
    /// The session with the most turns.
    public var longestChat: (title: String, turns: Int)?
    /// The earliest session read: the year is counted from here (older sessions may be archived away).
    public var countedSince: Date?
    public var snapshot: WrappedSnapshot
    public var coverage: WrappedCoverage

    /// All sessions this year, the person's and their agents'.
    public var allSessions: Int { chats + agentSpawned }
    /// No session this year: a new person, or a Mac that keeps none.
    public var isEmpty: Bool { allSessions == 0 }

    public var peakHour: Int? {
        guard let max = hours.max(), max > 0 else { return nil }
        return hours.firstIndex(of: max)
    }

    public var busiestMonth: Int? {
        guard let max = months.max(), max > 0 else { return nil }
        return months.firstIndex(of: max)
    }

    public var busiestWeekday: Int? {
        guard let max = weekdays.max(), max > 0 else { return nil }
        return weekdays.firstIndex(of: max)
    }

    public static func == (lhs: WrappedYear, rhs: WrappedYear) -> Bool { lhs.key == rhs.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }
    private var key: [String] {
        [String(year), String(chats), String(agentSpawned), String(turns), months.description, hours.description,
         String(activeDays), projects.description, agents.description, models.description, String(pullRequests),
         String(describing: busiestDay?.date), String(describing: longestStreak?.days), String(describing: firstChat?.title),
         String(describing: snapshot), String(describing: coverage)]
    }
}

extension WrappedYear {
    /// Counts `sessions` for `year` in `calendar`'s time zone. Sessions started before the year count
    /// only toward the days they were active in it.
    public static func compute(year: Int, sessions: [WrappedSession], snapshot: WrappedSnapshot,
                               coverage: WrappedCoverage, calendar: Calendar = .current) -> WrappedYear {
        let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1))!
        let end = calendar.date(from: DateComponents(year: year + 1, month: 1, day: 1))!
        let range = start..<end
        // One id once, whichever Mac listed it (a moved session can list twice).
        var seen = Set<String>()
        let unique = sessions.sorted { $0.createdAt < $1.createdAt }.filter { seen.insert($0.id).inserted }
        let started = unique.filter { range.contains($0.createdAt) }

        var months = Array(repeating: 0, count: 12)
        var hours = Array(repeating: 0, count: 24)
        var weekdays = Array(repeating: 0, count: 7)
        var perDay: [Int: Int] = [:]
        for session in started {
            let parts = calendar.dateComponents([.month, .hour, .weekday], from: session.createdAt)
            months[(parts.month ?? 1) - 1] += 1
            hours[parts.hour ?? 0] += 1
            weekdays[(parts.weekday ?? 1) - 1] += 1
            perDay[dayIndex(session.createdAt, from: start, calendar), default: 0] += 1
        }

        let dayCount = calendar.dateComponents([.day], from: start, to: end).day ?? 365
        var grid = Array(repeating: false, count: dayCount)
        for session in unique {
            for date in [session.createdAt, session.updatedAt] where range.contains(date) {
                let index = dayIndex(date, from: start, calendar)
                if grid.indices.contains(index) { grid[index] = true }
            }
        }

        let busiest = perDay.max { a, b in a.value == b.value ? a.key > b.key : a.value < b.value }
        let projectNames = started.map { projectName(cwd: $0.cwd) }
        let projects = rank(projectNames.compactMap { $0 })
        let pullRequests = Set(started.flatMap(\.pullRequests))
        let longest = started.max { a, b in a.turns == b.turns ? a.createdAt > b.createdAt : a.turns < b.turns }
        let first = started.first { !$0.startedByAgent } ?? started.first

        return WrappedYear(
            year: year,
            chats: started.filter { !$0.startedByAgent }.count,
            agentSpawned: started.filter(\.startedByAgent).count,
            turns: started.reduce(0) { $0 + max(0, $1.turns) },
            months: months, hours: hours, weekdays: weekdays,
            busiestDay: busiest.map { (date: calendar.date(byAdding: .day, value: $0.key, to: start)!, sessions: $0.value) },
            activeDays: grid.filter { $0 }.count,
            longestStreak: longestRun(grid).map {
                (days: $0.count, start: calendar.date(byAdding: .day, value: $0.start, to: start)!,
                 end: calendar.date(byAdding: .day, value: $0.start + $0.count - 1, to: start)!)
            },
            dayGrid: grid,
            projects: Array(projects.prefix(5)), projectCount: projects.count,
            agents: Array(rank(started.map { agentName($0.harness) }).prefix(5)),
            models: Array(rank(started.compactMap { $0.model.flatMap(modelName) }).prefix(5)),
            pullRequests: pullRequests.count,
            topPullRequestRepo: rank(pullRequests.compactMap(pullRequestRepo)).first,
            firstChat: first.map { (title: chatTitle($0), date: $0.createdAt, harness: agentName($0.harness)) },
            longestChat: longest.flatMap { $0.turns > 0 ? (title: chatTitle($0), turns: $0.turns) : nil },
            countedSince: started.first?.createdAt,
            snapshot: snapshot, coverage: coverage)
    }

    static func dayIndex(_ date: Date, from start: Date, _ calendar: Calendar) -> Int {
        calendar.dateComponents([.day], from: start, to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// The longest run of `true` in `grid`.
    static func longestRun(_ grid: [Bool]) -> (start: Int, count: Int)? {
        var best: (start: Int, count: Int)?
        var runStart = 0
        var run = 0
        for (index, active) in grid.enumerated() {
            if active {
                if run == 0 { runStart = index }
                run += 1
                if run > (best?.count ?? 0) { best = (runStart, run) }
            } else {
                run = 0
            }
        }
        return best
    }

    /// `names` counted, most first (ties by name), with each one's share.
    static func rank(_ names: [String]) -> [WrappedRank] {
        guard !names.isEmpty else { return [] }
        var counts: [String: Int] = [:]
        for name in names { counts[name, default: 0] += 1 }
        let total = Double(names.count)
        return counts.map { WrappedRank(name: $0.key, count: $0.value, share: Double($0.value) / total) }
            .sorted { $0.count == $1.count ? $0.name < $1.name : $0.count > $1.count }
    }

    /// The project a folder belongs to: the repository a worktree checks out (`…/repo/worktrees/x`,
    /// `…/.wt/checkouts/repo/x`), else the folder's own name. Nil for the root or the home folder.
    public static func projectName(cwd: String) -> String? {
        let parts = cwd.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard let last = parts.last else { return nil }
        if parts.count == 2, parts[0] == "Users" || parts[0] == "home" { return nil }
        if let index = parts.lastIndex(where: { $0 == "checkouts" }), index + 1 < parts.count {
            return parts[index + 1]
        }
        if let index = parts.lastIndex(where: { ["worktrees", ".worktrees", "worktree"].contains($0) }), index > 0,
           index < parts.count - 1 {
            return parts[index - 1]
        }
        return last
    }

    /// A harness id as people say it.
    public static func agentName(_ harness: String) -> String {
        let id = harness.lowercased()
        if id.hasPrefix("claude") { return "Claude Code" }
        if id.hasPrefix("codex") { return "Codex" }
        if id.hasPrefix("gemini") { return "Gemini CLI" }
        if id.hasPrefix("opencode") { return "OpenCode" }
        if id.hasPrefix("amp") { return "Amp" }
        if id.hasPrefix("cursor") { return "Cursor" }
        if id.hasPrefix("goose") { return "Goose" }
        return AgentSettingChoice.name(for: harness)
    }

    /// A model id without its date stamp (`claude-opus-4-5-20251101` → `claude-opus-4-5`). Nil when empty.
    public static func modelName(_ model: String) -> String? {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var parts = trimmed.split(separator: "-").map(String.init)
        if let last = parts.last, last.count == 8, last.allSatisfy(\.isNumber), parts.count > 1 { parts.removeLast() }
        return parts.joined(separator: "-")
    }

    /// `owner/repo` of a GitHub pull request URL.
    public static func pullRequestRepo(_ url: String) -> String? {
        guard let components = URLComponents(string: url), let host = components.host, host.hasSuffix("github.com") else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[2] == "pull" else { return nil }
        return "\(parts[0])/\(parts[1])"
    }

    static func chatTitle(_ session: WrappedSession) -> String {
        let title = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return "New chat" }
        return title.count > 90 ? String(title.prefix(89)) + "…" : title
    }
}
