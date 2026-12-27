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

    @MainActor public var waits: Bool { until.map { now() < $0 } ?? false }

    /// The question ended: `cancelled`, or with any other answer.
    @MainActor public mutating func ended(cancelled: Bool) {
        until = cancelled ? now() + next : nil
        next = cancelled ? min(next * 2, Self.longest) : Self.first
    }
}
