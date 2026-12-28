public import Foundation

/// How a Touch ID or password question ended.
public nonisolated enum OwnerAnswer: Sendable {
    case yes
    /// The person pressed Cancel in the question.
    case cancelled
    /// Any other end that proves nothing: a wrong finger or password, macOS or cmux took the question away, or this Mac
    /// cannot ask.
    case failed
}

/// The wait after a cancelled Touch ID or password question that any press may start (a consent card's other way, a
/// `--confirm` card's, a security setting's). A program could put it up again without end until the person gives in:
/// each cancelled one doubles the wait, and an answer ends it. The person's own click on the card does not wait.
public nonisolated struct OwnerQuestionPause {
    public static let first: Duration = .seconds(10)
    public static let longest: Duration = .seconds(300)

    /// The time now (tests move it by hand).
    private let now: @MainActor () -> ContinuousClock.Instant
    private var until: ContinuousClock.Instant?
    private var next = Self.first

    public init(now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    @MainActor public var waits: Bool { left != nil }

    /// How long the question still waits; nil when it may come.
    @MainActor public var left: Duration? {
        guard let until, case let left = now().duration(to: until), left > .zero else { return nil }
        return left
    }

    /// `left` in words.
    public static func text(_ left: Duration) -> String { "" }

    /// The question ended with `answer`.
    @MainActor public mutating func ended(_ answer: OwnerAnswer) {
        let cancelled = answer != .yes
        until = cancelled ? now() + next : nil
        next = cancelled ? min(next * 2, Self.longest) : Self.first
    }
}
