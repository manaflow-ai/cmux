/// Cooldown gate for app-activation refreshes so rapid Cmd-Tab focus switches do not re-spawn
/// CLI probes and cloud directory reads that just succeeded.
///
/// Explicit refreshes (sign-in, link file vnode changes, Add Server, manual refresh) bypass this
/// gate; only completed reads advance the timestamp, so failed reads retry on the next activation.
public nonisolated struct ActivationRefreshGate: Sendable, Equatable {
    public let minInterval: Duration
    public private(set) var lastCompleted: ContinuousClock.Instant?

    public init(minInterval: Duration = .seconds(60)) {
        self.minInterval = minInterval
    }

    public func shouldRefreshOnActivation(now: ContinuousClock.Instant) -> Bool {
        guard let lastCompleted else { return true }
        return lastCompleted.duration(to: now) >= minInterval
    }

    public mutating func recordCompleted(at now: ContinuousClock.Instant) {
        lastCompleted = now
    }

    public mutating func reset() {
        lastCompleted = nil
    }
}
