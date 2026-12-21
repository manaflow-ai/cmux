import Foundation

/// Sample activities for SwiftUI previews, the DEBUG demo launch and the screenshot tour.
/// Every state the Lock Screen and the Dynamic Island draw has one entry.
public enum MacActivityFixture: String, CaseIterable, Sendable {
    case working
    case workingMany
    case chiefTask
    case permission
    case question
    case questionNoOptions
    case severalWaiting
    case done
    case failed
    case previewsOff
    /// What a push from the service writes: fixed words, no agent text, no counts.
    case fromService

    public static let macID = "fixture-mac"
    public static let attributes = MacActivityAttributes(macID: macID, macName: "Studio")

    public func state(now: Date = Date()) -> MacActivityAttributes.ContentState {
        let started = now.addingTimeInterval(-252)
        switch self {
        case .working:
            return .init(phase: .working, headline: Headline.working(agent: "Claude", count: 1), detail: "Running the iOS kit tests",
                         agent: "Claude", workspace: "cmux", sessionID: "s-claude", startedAt: started, progress: 0.42,
                         working: 1, updatedAt: now)
        case .workingMany:
            return .init(phase: .working, headline: Headline.working(agent: nil, count: 3), detail: "Claude: refactoring the push sender",
                         agent: "Claude", workspace: "cmux", sessionID: "s-claude", startedAt: started, progress: nil,
                         working: 3, updatedAt: now)
        case .chiefTask:
            return .init(phase: .working, headline: Headline.working(agent: "Chief", count: 1), detail: "Triaging 4 new GitHub issues",
                         agent: "Chief", workspace: nil, sessionID: "chief", startedAt: started, progress: 0.75, working: 1, updatedAt: now)
        case .permission:
            return .init(phase: .needsYou, headline: Headline.needsYou(agent: "Claude", count: 1), detail: "Run `bun test webviews`?",
                         agent: "Claude", workspace: "cmux", sessionID: "s-claude", startedAt: started, working: 0, waiting: 1,
                         ask: ActivityAsk(eventID: "fixture-permission", kind: .permission, allowsAlways: true), updatedAt: now)
        case .question:
            return .init(phase: .needsYou, headline: Headline.needsYou(agent: "Codex", count: 1), detail: "Which branch should I base the fix on?",
                         agent: "Codex", workspace: "cmux", sessionID: "s-codex", startedAt: started, working: 1, waiting: 1,
                         ask: ActivityAsk(eventID: "fixture-question", kind: .question, options: ["main", "feat-cmux-next", "release"]),
                         updatedAt: now)
        case .questionNoOptions:
            return .init(phase: .needsYou, headline: Headline.needsYou(agent: "Codex", count: 1), detail: "What should the new setting be called?",
                         agent: "Codex", workspace: "cmux", sessionID: "s-codex", working: 0, waiting: 1,
                         ask: ActivityAsk(eventID: "fixture-open-question", kind: .question), updatedAt: now)
        case .severalWaiting:
            return .init(phase: .needsYou, headline: Headline.needsYou(agent: nil, count: 3), detail: "Run `git push --force-with-lease`?",
                         agent: "Claude", workspace: "cmux", sessionID: "s-claude", working: 2, waiting: 3,
                         ask: ActivityAsk(eventID: "fixture-several", kind: .permission), updatedAt: now)
        case .done:
            return .init(phase: .done, headline: Headline.done(agent: "Claude", count: 1), detail: "All 214 tests pass. Opened PR #4821.",
                         agent: "Claude", workspace: "cmux", sessionID: "s-claude", progress: 1, working: 0, updatedAt: now)
        case .failed:
            return .init(phase: .failed, headline: Headline.failed(agent: "Codex"), detail: "xcodebuild exited with code 65",
                         agent: "Codex", workspace: "cmux", sessionID: "s-codex", working: 0, updatedAt: now)
        case .previewsOff:
            return .init(phase: .needsYou, headline: Headline.needsYou(agent: "Claude", count: 1), detail: nil, agent: "Claude",
                         sessionID: "s-claude", working: 1, waiting: 1,
                         ask: ActivityAsk(eventID: "fixture-private", kind: .permission), updatedAt: now)
        case .fromService:
            return .init(phase: .needsYou, headline: Headline.needsYou(agent: nil, count: 1), waiting: 1,
                         ask: ActivityAsk(eventID: "fixture-service", kind: .permission), updatedAt: now)
        }
    }
}
