import Foundation

/// How soon the connection subscribes again after the daemon ended its event subscription
/// (`overflow`: the app fell behind its 4,096-event mailbox).
///
/// A subscribe is followed by the store's resync, a full `list-workspaces` (6.9 MB at ~1,500
/// workspaces), and that reply queued on the socket can itself hold back events until the daemon
/// overflows again. So the first overflow after a quiet spell subscribes at once, and repeats space
/// their subscribes from `initial` doubling to `maximum`: an app that stays too slow is a few seconds
/// stale, never in a subscribe/resync storm. `quiet` without an overflow starts the spacing over.
public struct ResubscribePolicy: Sendable, Hashable {
    public var initial: Duration
    public var maximum: Duration
    public var quiet: Duration

    public init(initial: Duration, maximum: Duration, quiet: Duration) {
        self.initial = initial
        self.maximum = maximum
        self.quiet = quiet
    }

    /// At once, then 1, 2, 4, 8, 10, 10 … s while overflows come less than a minute apart.
    public static let standard = ResubscribePolicy(initial: .seconds(1), maximum: .seconds(10), quiet: .seconds(60))
}

/// The spacing state of ``ResubscribePolicy``: one ``next(at:)`` per overflow.
struct ResubscribePacer: Sendable {
    let policy: ResubscribePolicy
    private var last: ContinuousClock.Instant?
    private var delay: Duration = .zero

    init(_ policy: ResubscribePolicy) {
        self.policy = policy
    }

    /// The wait before subscribing again after an overflow that arrived at `now`.
    mutating func next(at now: ContinuousClock.Instant) -> Duration {
        defer { last = now }
        guard let last, now - last < policy.quiet else {
            delay = .zero
            return .zero
        }
        delay = delay == .zero ? policy.initial : min(delay * 2, policy.maximum)
        return delay
    }
}
