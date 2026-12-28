import Foundation

/// How a Touch ID or password question ended.
public nonisolated enum OwnerAnswer: Sendable {
    case yes
    /// The person pressed Cancel in the question.
    case cancelled
    /// macOS or cmux took the question away before the person answered it: a program can cause that (it ends the command
    /// that asked, or puts another app in front).
    case takenAway
    /// Any other end that proves nothing: a wrong finger or password, or this Mac cannot ask.
    case failed
}

/// The wait after a cancelled Touch ID or password question that any press may start (a consent card's other way, a
/// `--confirm` card's, a security setting's). A program could put it up again without end until the person gives in:
/// each cancelled one doubles the wait, and a yes or a quiet hour ends that. One that was taken away waits ``first`` each
/// time, since the person refused nothing. The person's own click on the card does not wait.
public nonisolated struct OwnerQuestionPause {
    public static let first: Duration = .seconds(10)
    public static let longest: Duration = .seconds(300)
    /// This long with no cancelled question, and the next wait is ``first`` again.
    public static let quiet: Duration = .seconds(3600)

    /// The time now (tests move it by hand).
    private let now: @MainActor () -> ContinuousClock.Instant
    private var until: ContinuousClock.Instant?
    private var next = Self.first
    /// When a question was last cancelled.
    private var cancelled: ContinuousClock.Instant?

    public init(now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    @MainActor public var waits: Bool { left != nil }

    /// How long the question still waits; nil when it may come.
    @MainActor public var left: Duration? {
        guard let until, case let left = now().duration(to: until), left > .zero else { return nil }
        return left
    }

    /// `left` in words, never less than it is: seconds in the last minute, whole minutes before.
    public static func text(_ left: Duration) -> String {
        let seconds = Int((left / .seconds(1)).rounded(.up))
        return Duration.seconds(seconds < 60 ? seconds : (seconds + 59) / 60 * 60).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }

    /// The question ended with `answer`. One that failed proves nothing and changes nothing here.
    @MainActor public mutating func ended(_ answer: OwnerAnswer) {
        switch answer {
        case .failed: return
        case .takenAway:
            let end = now() + Self.first
            until = max(until ?? end, end)
        case .yes: (until, next) = (nil, Self.first)
        case .cancelled:
            let now = self.now()
            if let cancelled, cancelled.duration(to: now) >= Self.quiet { next = Self.first }
            (cancelled, until, next) = (now, now + next, min(next * 2, Self.longest))
        }
    }
}
