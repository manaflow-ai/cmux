#if DEBUG
import Foundation

/// DEBUG only: a made-up account's year, for previews, simulator captures and mock mode. Compiled out of
/// every shipping build, so a shipped Wrapped only ever counts the person's own sessions.
/// `-cmux-mobile-wrapped-fixture full|light|empty|unreachable` picks it at launch.
@MainActor
public final class WrappedFixtureSource: WrappedSessionSource {
    public enum Kind: String, Sendable { case full, light, empty, unreachable }

    public let kind: Kind
    private let sessions: [WrappedSession]

    public init(kind: Kind, year: Int, calendar: Calendar = .current) {
        self.kind = kind
        switch kind {
        case .full: sessions = Self.make(year: year, count: 1_480, calendar: calendar)
        case .light: sessions = Self.make(year: year, count: 9, calendar: calendar)
        case .empty, .unreachable: sessions = []
        }
    }

    /// The fixture the launch asks for, if any.
    public static func requested(arguments: [String] = ProcessInfo.processInfo.arguments) -> Kind? {
        guard let index = arguments.firstIndex(of: "-cmux-mobile-wrapped-fixture"), index + 1 < arguments.count else { return nil }
        return Kind(rawValue: arguments[index + 1])
    }

    public static let macs: [(id: String, name: String)] = [("fixture-mac-1", "Studio"), ("fixture-mac-2", "MacBook Pro")]

    public func canReadWrappedSessions(on macID: String) -> Bool { kind != .unreachable }

    public func wrappedSessions(on macID: String, cursor: String?) async throws -> (sessions: [WrappedSession], next: String?) {
        let mine = sessions.filter { $0.macID == macID }
        let start = Int(cursor ?? "0") ?? 0
        let end = min(mine.count, start + WrappedLoader.pageSize)
        try? await Task.sleep(for: .milliseconds(120))
        return (Array(mine[start..<end]), end < mine.count ? String(end) : nil)
    }

    public static let snapshot = WrappedSnapshot(macs: 2, workspaces: 14, terminals: 37, agentTabs: 11, browsers: 4)

    /// A deterministic year: more work on weekdays and in the autumn, peaking in the evening.
    static func make(year: Int, count: Int, calendar: Calendar) -> [WrappedSession] {
        var random = SplitMix(seed: UInt64(year) &* 7919 &+ UInt64(count))
        let start = calendar.date(from: DateComponents(year: year, month: 1, day: 6))!
        let projects = ["/Users/me/src/cmux", "/Users/me/src/cmux/worktrees/ios-wrapped", "/Users/me/src/website",
                        "/Users/me/src/infra", "/Users/me/src/notes", "/Users/me/src/cmux/worktrees/sidebar"]
        let projectWeights = [34, 20, 14, 10, 6, 16]
        let harnesses = [("claude", ["claude-opus-4-5-20251101", "claude-sonnet-4-5"]), ("codex", ["gpt-5.2-codex", "gpt-5.1"]),
                         ("gemini", ["gemini-3-pro"])]
        let titles = ["Fix the flaky sidebar test", "Ship the iOS share sheet", "Why is CI red on main?",
                      "Refactor the link retry loop", "Write the launch post", "Port the tab strip to Rust",
                      "Profile the terminal renderer", "Add dark mode to the docs site", "Triage the crash reports"]
        let days = count < 50 ? 40 : 340
        return (0..<count).map { index in
            // The first session opens the year (the first-chat card names it).
            var day = index == 0 ? 0 : Int(random.next() % UInt64(days))
            // Autumn crunch: a third of the work lands in September to November.
            if count >= 50, index > 0, random.next() % 3 == 0 { day = 240 + Int(random.next() % 90) }
            let hour = index == 0 ? 10 : [9, 10, 11, 14, 15, 16, 20, 21, 21, 22, 22, 23, 1][Int(random.next() % 13)]
            let created = calendar.date(byAdding: DateComponents(day: day, hour: hour, minute: Int(random.next() % 60)), to: start)!
            let pick = Int(random.next() % 100)
            var acc = 0
            let project = projects[projectWeights.firstIndex { acc += $0; return pick < acc } ?? 0]
            let harness = harnesses[[0, 0, 0, 1, 1, 2][Int(random.next() % 6)]]
            let spawned = random.next() % 5 == 0
            let prs = random.next() % 9 == 0
                ? ["https://github.com/acme/\(project.contains("website") ? "website" : "cmux")/pull/\(1000 + index)"] : []
            return WrappedSession(
                id: "fx-\(index)", macID: macs[index % 3 == 0 ? 1 : 0].id, harness: harness.0,
                model: harness.1[Int(random.next() % UInt64(harness.1.count))], cwd: project,
                title: index == 0 ? "Set up cmux on the new Mac" : titles[index % titles.count],
                createdAt: created, updatedAt: created.addingTimeInterval(Double(random.next() % 7_200)),
                turns: spawned ? 1 + Int(random.next() % 4) : 1 + Int(random.next() % 40),
                pullRequests: prs, startedByAgent: spawned)
        }
    }

    struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
#endif
